# frozen_string_literal: true

require_relative "test_helper"

class StoreTest < WorkingBroTestCase
  def test_enqueue_reserve_and_ack
    jid = @store.enqueue(job_class: "ExampleJob", args: [42], queue: "default")

    assert_equal 1, @store.queue_size("default")
    assert_equal "ready", @store.job(jid).fetch("state")

    reservation = @store.reserve(queue: "default", process_id: "worker-1")

    assert_equal jid, reservation.jid
    assert_equal [42], reservation.args
    assert_equal "reserved", @store.job(jid).fetch("state")
    assert_equal 1, @store.inflight_size("worker-1")

    @store.ack(reservation, process_id: "worker-1")

    assert_equal "succeeded", @store.job(jid).fetch("state")
    assert_equal 0, @store.inflight_size("worker-1")
  end

  def test_failed_job_waits_for_retry_and_is_promoted
    jid = @store.enqueue(job_class: "ExampleJob", args: [], queue: "default", max_retries: 2)
    reservation = @store.reserve(queue: "default", process_id: "worker-1")

    assert_equal :retry_wait, @store.fail(reservation, RuntimeError.new("broken"), process_id: "worker-1")
    assert_equal "retry_wait", @store.job(jid).fetch("state")

    @store.redis.zadd(@store.keys.retries, 0, jid)
    result = @store.promote_due

    assert_equal 1, result.fetch(:retries)
    assert_equal "ready", @store.job(jid).fetch("state")
    assert_equal 1, @store.queue_size("default")
  end

  def test_scheduled_job_is_promoted_atomically
    jid = @store.enqueue(
      job_class: "ExampleJob",
      args: [],
      queue: "mailers",
      at: @store.redis_time + 600
    )

    assert_equal "scheduled", @store.job(jid).fetch("state")
    assert_equal 0, @store.queue_size("mailers")

    @store.redis.zadd(@store.keys.scheduled, 0, jid)
    result = @store.promote_due

    assert_equal 1, result.fetch(:scheduled)
    assert_equal "ready", @store.job(jid).fetch("state")
  end

  def test_dead_process_jobs_are_recovered
    @store.register_process("dead-worker")
    jid = @store.enqueue(job_class: "ExampleJob", args: [], queue: "default")
    @store.reserve(queue: "default", process_id: "dead-worker")
    @store.redis.zadd(@store.keys.processes, 0, "dead-worker")

    result = @store.reap_dead_processes

    assert_equal 1, result.fetch(:recovered)
    assert_equal "ready", @store.job(jid).fetch("state")
    assert_equal "1", @store.job(jid).fetch("crash_count")
    assert_equal 1, @store.queue_size("default")
  end

  def test_repeated_orphans_are_quarantined
    jid = @store.enqueue(job_class: "MemoryBombJob", args: [], queue: "default")

    3.times do |index|
      process_id = "dead-worker-#{index}"
      @store.register_process(process_id)
      @store.reserve(queue: "default", process_id: process_id)
      @store.redis.zadd(@store.keys.processes, 0, process_id)
      @store.reap_dead_processes
    end

    job = @store.job(jid)
    assert_equal "dead", job.fetch("state")
    assert_equal "3", job.fetch("crash_count")
    assert_equal "WorkingBro::PoisonJob", job.fetch("error_class")
    assert_equal 0, @store.queue_size("default")
    assert_equal 0, @store.busy_size(job_class: "MemoryBombJob")
    assert_equal 1, @store.dead_size(job_class: "MemoryBombJob")
  end

  def test_stale_attempt_cannot_ack_recovered_job
    @store.register_process("dead-worker")
    jid = @store.enqueue(job_class: "ExampleJob", args: [], queue: "default")
    stale = @store.reserve(queue: "default", process_id: "dead-worker")
    @store.redis.zadd(@store.keys.processes, 0, "dead-worker")
    @store.reap_dead_processes

    assert_raises(WorkingBro::StaleReservation) do
      @store.ack(stale, process_id: "dead-worker")
    end
    assert_equal "ready", @store.job(jid).fetch("state")
  end

  def test_queue_can_be_paused
    @store.enqueue(job_class: "ExampleJob", args: [], queue: "default")
    @store.pause("default")

    assert @store.paused?("default")
    assert_nil @store.reserve(queue: "default", process_id: "worker-1")

    @store.unpause("default")
    refute_nil @store.reserve(queue: "default", process_id: "worker-1")
  end

  def test_per_minute_metrics_count_enqueues_and_attempt_outcomes
    success_jid = @store.enqueue(job_class: "SuccessJob", args: [], queue: "critical")
    failure_jid = @store.enqueue(job_class: "FailureJob", args: [], queue: "bulk", max_retries: 1)
    success = @store.reserve(queue: "critical", process_id: "worker-success")
    failure = @store.reserve(queue: "bulk", process_id: "worker-failure")

    @store.ack(success, process_id: "worker-success")
    @store.fail(failure, RuntimeError.new("broken"), process_id: "worker-failure")

    metrics = @store.minute_metrics(minutes: 1, queues: %w[critical bulk])
    critical = metrics.find { |row| row["queue"] == "critical" }
    bulk = metrics.find { |row| row["queue"] == "bulk" }

    assert_equal success_jid, success.jid
    assert_equal failure_jid, failure.jid
    assert_equal({ "enqueued" => 1, "success" => 1, "failure" => 0 }, critical.slice("enqueued", "success", "failure"))
    assert_equal({ "enqueued" => 1, "success" => 0, "failure" => 1 }, bulk.slice("enqueued", "success", "failure"))
    metric_key = @store.keys.metrics_minute(critical.fetch("bucket"), "critical")
    assert_operator @store.redis.ttl(metric_key), :positive?
  end

  def test_stale_ack_does_not_increment_success_twice
    @store.enqueue(job_class: "OnceJob", args: [], queue: "default")
    reservation = @store.reserve(queue: "default", process_id: "worker-1")
    @store.ack(reservation, process_id: "worker-1")

    assert_raises(WorkingBro::StaleReservation) do
      @store.ack(reservation, process_id: "worker-1")
    end

    metric = @store.minute_metrics(minutes: 1, queues: ["default"]).first
    assert_equal 1, metric.fetch("success")
  end

  def test_job_class_registry_uses_application_class_for_active_job
    @store.enqueue(job_class: "NativeJob", args: [], queue: "default")
    @store.enqueue(
      job_class: "WorkingBro::ActiveJobWrapper",
      args: [{ "job_class" => "WrappedJob", "arguments" => [] }],
      queue: "default"
    )

    assert_equal %w[NativeJob WrappedJob], @store.job_classes
    refute_includes @store.job_classes, "WorkingBro::ActiveJobWrapper"
  end

  def test_class_indexes_follow_job_state_transitions
    jid = @store.enqueue(job_class: "IndexedJob", args: [], queue: "indexed", max_retries: 1)

    assert_equal 1, @store.queue_size("indexed", job_class: "IndexedJob")
    assert_equal [jid], @store.queued_jobs("indexed", job_class: "IndexedJob").map { |job| job.fetch("jid") }

    reservation = @store.reserve(queue: "indexed", process_id: "indexed-worker")
    assert_equal 0, @store.queue_size("indexed", job_class: "IndexedJob")
    assert_equal 1, @store.busy_size(job_class: "IndexedJob")

    @store.fail(reservation, RuntimeError.new("retry"), process_id: "indexed-worker")
    assert_equal 0, @store.busy_size(job_class: "IndexedJob")
    assert_equal 1, @store.retry_size(job_class: "IndexedJob")

    @store.redis.zadd(@store.keys.retries, 0, jid)
    @store.promote_due
    assert_equal 0, @store.retry_size(job_class: "IndexedJob")
    assert_equal 1, @store.queue_size("indexed", job_class: "IndexedJob")

    reservation = @store.reserve(queue: "indexed", process_id: "indexed-worker")
    @store.fail(reservation, RuntimeError.new("dead"), process_id: "indexed-worker")
    assert_equal 0, @store.busy_size(job_class: "IndexedJob")
    assert_equal 1, @store.dead_size(job_class: "IndexedJob")

    scheduled_jid = @store.enqueue(
      job_class: "ScheduledIndexJob",
      args: [],
      queue: "indexed",
      at: @store.redis_time + 600
    )
    assert_equal 1, @store.scheduled_size(job_class: "ScheduledIndexJob")
    @store.redis.zadd(@store.keys.scheduled, 0, scheduled_jid)
    @store.promote_due
    assert_equal 0, @store.scheduled_size(job_class: "ScheduledIndexJob")
    assert_equal 1, @store.queue_size("indexed", job_class: "ScheduledIndexJob")
  end

  def test_class_indexes_follow_ack_and_orphan_recovery
    succeeded_jid = @store.enqueue(job_class: "SucceededIndexJob", args: [], queue: "success")
    succeeded = @store.reserve(queue: "success", process_id: "success-worker")
    assert_equal succeeded_jid, succeeded.jid
    @store.ack(succeeded, process_id: "success-worker")
    assert_equal 0, @store.busy_size(job_class: "SucceededIndexJob")

    @store.register_process("crashed-worker")
    recovered_jid = @store.enqueue(job_class: "RecoveredIndexJob", args: [], queue: "recovery")
    @store.reserve(queue: "recovery", process_id: "crashed-worker")
    @store.redis.zadd(@store.keys.processes, 0, "crashed-worker")
    @store.reap_dead_processes

    assert_equal 0, @store.busy_size(job_class: "RecoveredIndexJob")
    assert_equal 1, @store.queue_size("recovery", job_class: "RecoveredIndexJob")
    assert_equal [recovered_jid], @store.queued_jobs("recovery", job_class: "RecoveredIndexJob").map { |job| job.fetch("jid") }
  end
end
