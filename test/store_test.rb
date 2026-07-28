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

  def test_identical_enqueue_with_same_jid_is_idempotent
    jid = "stable-job-id"
    2.times do
      assert_equal jid, @store.enqueue(
        job_class: "ExampleJob",
        args: [42],
        queue: "default",
        jid:
      )
    end

    assert_equal 1, @store.queue_size("default")
    assert_equal 1, @store.recent_events(limit: 10).count { |event| event["jid"] == jid }
    metric = @store.minute_metrics(minutes: 1, queues: ["default"]).first
    assert_equal 1, metric.fetch("enqueued")
    signature = @store.job(jid).fetch("unique_signature")
    assert_equal jid, @store.redis.get(@store.keys.unique_job(signature))
  end

  def test_reusing_jid_for_different_payload_is_rejected
    jid = @store.enqueue(job_class: "ExampleJob", args: [1], queue: "default", jid: "conflict")

    error = assert_raises(WorkingBro::InvalidJob) do
      @store.enqueue(job_class: "ExampleJob", args: [2], queue: "default", jid:)
    end

    assert_match(/different enqueue/, error.message)
    assert_equal 1, @store.queue_size("default")
  end

  def test_same_class_and_canonical_arguments_return_the_active_job
    first = @store.enqueue(
      job_class: "UniqueJob",
      args: [{ "b" => 2, "a" => 1 }],
      queue: "default"
    )
    duplicate = @store.enqueue(
      job_class: "UniqueJob",
      args: [{ "a" => 1, "b" => 2 }],
      queue: "other"
    )

    assert_equal first, duplicate
    assert_equal 1, @store.queue_size("default")
    assert_equal 0, @store.queue_size("other")
    assert_equal 1, @store.recent_events.count { |event| event["jid"] == first }
  end

  def test_concurrent_duplicate_enqueues_create_one_job
    gate = Queue.new
    threads = 20.times.map do
      Thread.new do
        gate.pop
        @store.enqueue(job_class: "ConcurrentUniqueJob", args: [42], queue: "default")
      end
    end
    20.times { gate << true }
    jids = threads.map(&:value)

    assert_equal 1, jids.uniq.length
    assert_equal 1, @store.queue_size("default")
    assert_equal 1, @store.recent_events.count { |event| event["jid"] == jids.first }
  end

  def test_uniqueness_is_held_while_scheduled_running_and_retrying
    scheduled = @store.enqueue(
      job_class: "ScheduledUniqueJob",
      args: [1],
      queue: "default",
      at: @store.redis_time + 600
    )
    assert_equal scheduled, @store.enqueue(job_class: "ScheduledUniqueJob", args: [1], queue: "other")

    running = @store.enqueue(job_class: "RunningUniqueJob", args: [1], queue: "running")
    reservation = @store.reserve(queue: "running", process_id: "worker")
    assert_equal running, @store.enqueue(job_class: "RunningUniqueJob", args: [1], queue: "other")

    retrying = @store.enqueue(job_class: "RetryUniqueJob", args: [1], queue: "retry", max_retries: 1)
    retry_reservation = @store.reserve(queue: "retry", process_id: "retry-worker")
    @store.fail(retry_reservation, RuntimeError.new("retry"), process_id: "retry-worker")
    assert_equal retrying, @store.enqueue(job_class: "RetryUniqueJob", args: [1], queue: "other")

    @store.ack(reservation, process_id: "worker")
  end

  def test_uniqueness_can_be_disabled_or_released_when_execution_starts
    first = @store.enqueue(job_class: "RepeatableJob", args: [1], queue: "default", unique: false)
    second = @store.enqueue(job_class: "RepeatableJob", args: [1], queue: "default", unique: false)
    refute_equal first, second

    locked = @store.enqueue(job_class: "StartUniqueJob", args: [1], queue: "start", unique: :until_executing)
    @store.reserve(queue: "start", process_id: "worker")
    replacement = @store.enqueue(job_class: "StartUniqueJob", args: [1], queue: "start", unique: :until_executing)
    refute_equal locked, replacement
  end

  def test_uniqueness_lock_can_have_a_safety_ttl
    jid = @store.enqueue(job_class: "ExpiringLockJob", args: [], queue: "default", unique_for: 60)
    signature = @store.job(jid).fetch("unique_signature")

    assert_operator @store.redis.ttl(@store.keys.unique_job(signature)), :>, 0
  end

  def test_terminal_job_releases_uniqueness
    original = @store.enqueue(job_class: "ReusableJob", args: [1], queue: "default")
    reservation = @store.reserve(queue: "default", process_id: "worker")
    @store.ack(reservation, process_id: "worker")

    replacement = @store.enqueue(job_class: "ReusableJob", args: [1], queue: "default")

    refute_equal original, replacement
    assert_equal "succeeded", @store.job(original).fetch("state")
    assert_equal "ready", @store.job(replacement).fetch("state")

    assert_equal :deleted, @store.delete_job(original)
    assert_equal replacement, @store.enqueue(job_class: "ReusableJob", args: [1], queue: "other")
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

  def test_retry_window_non_retryable_errors_and_backtraces
    deadline_jid = @store.enqueue(
      job_class: "DeadlineJob", args: [], queue: "deadline",
      max_retries: 5, retry_for: 1, backtrace: 2
    )
    deadline = @store.reserve(queue: "deadline", process_id: "worker")
    error = RuntimeError.new("late")
    error.set_backtrace(%w[line1 line2 line3])
    assert_equal :dead, @store.fail(deadline, error, process_id: "worker", retry_delay: 2)
    assert_equal "retry_window", @store.job(deadline_jid).fetch("exhausted_reason")
    assert_equal 2.0, @store.job(deadline_jid).fetch("last_retry_delay").to_f
    assert_equal %w[line1 line2], JSON.parse(@store.job(deadline_jid).fetch("backtrace"))

    discard_jid = @store.enqueue(job_class: "DiscardJob", args: [], queue: "discard", max_retries: 5)
    discard = @store.reserve(queue: "discard", process_id: "worker")
    assert_equal :dead, @store.fail(discard, ArgumentError.new("bad"), process_id: "worker", retryable: false)
    assert_equal "non_retryable", @store.job(discard_jid).fetch("exhausted_reason")
  end

  def test_latency_and_execution_duration_are_recorded
    jid = @store.enqueue(job_class: "TimedJob", args: [], queue: "timed")
    @store.redis.hset(@store.keys.job(jid), "ready_at", @store.redis_time - 2)
    reservation = @store.reserve(queue: "timed", process_id: "worker")
    @store.ack(reservation, process_id: "worker")

    job = @store.job(jid)
    assert_operator job.fetch("queue_latency").to_f, :>=, 1.9
    assert_operator job.fetch("execution_duration").to_f, :>=, 0
    assert_operator @store.attempts_for(jid).first.fetch("execution_duration").to_f, :>=, 0
  end

  def test_invariant_checker_reports_corrupt_state
    jid = @store.enqueue(job_class: "InvariantJob", args: [], queue: "default")
    assert_empty @store.check_invariants

    @store.redis.lrem(@store.keys.queue("default"), 1, jid)
    issues = @store.check_invariants

    assert_includes issues.map { |issue| issue.fetch("type") }, "job_missing_from_state_index"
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
    assert_equal "3", job.fetch("total_crash_count")
    assert_equal "WorkingBro::PoisonJob", job.fetch("error_class")
    assert_equal 0, @store.queue_size("default")
    assert_equal 0, @store.busy_size(job_class: "MemoryBombJob")
    assert_equal 1, @store.dead_size(job_class: "MemoryBombJob")
  end

  def test_poison_crashes_are_counted_in_a_rolling_window
    @store.configuration.crash_window = 86_400
    jid = @store.enqueue(job_class: "SlowBurnJob", args: [], queue: "default")

    2.times { |index| orphan_once(jid, "old-worker-#{index}") }
    old_score = @store.redis_time - @store.configuration.crash_window - 1
    members = @store.redis.zrange(@store.keys.job_crashes(jid), 0, -1)
    members.each { |member| @store.redis.zadd(@store.keys.job_crashes(jid), old_score, member) }

    orphan_once(jid, "current-worker-1")
    job = @store.job(jid)
    assert_equal "ready", job.fetch("state")
    assert_equal "1", job.fetch("crash_count")
    assert_equal "3", job.fetch("total_crash_count")

    orphan_once(jid, "current-worker-2")
    orphan_once(jid, "current-worker-3")
    job = @store.job(jid)
    assert_equal "dead", job.fetch("state")
    assert_equal "3", job.fetch("crash_count")
    assert_equal "5", job.fetch("total_crash_count")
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

  def test_coordinator_lease_has_single_owner_and_can_be_renewed
    first = @store.acquire_coordinator("worker-1", ttl: 1)

    refute_nil first
    assert_nil @store.acquire_coordinator("worker-2", ttl: 1)
    renewed = @store.acquire_coordinator("worker-1", lease: first, ttl: 1)
    assert_equal first.token, renewed.token
    assert @store.release_coordinator(renewed)
    refute @store.release_coordinator(renewed)

    second = @store.acquire_coordinator("worker-2", ttl: 1)
    refute_nil second
    refute_equal first.token, second.token
  end

  def test_stale_coordinator_cannot_promote_scheduled_jobs
    jid = @store.enqueue(
      job_class: "ScheduledJob",
      args: [],
      queue: "default",
      at: @store.redis_time + 600
    )
    @store.redis.zadd(@store.keys.scheduled, 0, jid)
    stale = @store.acquire_coordinator("worker-stale", ttl: 1)
    @store.redis.del(@store.keys.coordinator_lock)
    current = @store.acquire_coordinator("worker-current", ttl: 1)

    assert_raises(WorkingBro::StaleCoordinatorLease) do
      @store.promote_due(coordinator_lease: stale)
    end
    assert_equal "scheduled", @store.job(jid).fetch("state")
    assert_equal 0, @store.queue_size("default")

    result = @store.promote_due(coordinator_lease: current)
    assert_equal 1, result.fetch(:scheduled)
    assert_equal "ready", @store.job(jid).fetch("state")
  end

  def test_stale_coordinator_cannot_recover_dead_processes
    @store.register_process("dead-worker")
    jid = @store.enqueue(job_class: "RecoverJob", args: [], queue: "default")
    @store.reserve(queue: "default", process_id: "dead-worker")
    @store.redis.zadd(@store.keys.processes, 0, "dead-worker")
    stale = @store.acquire_coordinator("worker-stale", ttl: 1)
    @store.redis.del(@store.keys.coordinator_lock)
    current = @store.acquire_coordinator("worker-current", ttl: 1)

    assert_raises(WorkingBro::StaleCoordinatorLease) do
      @store.reap_dead_processes(coordinator_lease: stale)
    end
    assert_equal "reserved", @store.job(jid).fetch("state")

    result = @store.reap_dead_processes(coordinator_lease: current)
    assert_equal 1, result.fetch(:recovered)
    assert_equal "ready", @store.job(jid).fetch("state")
  end

  def test_stale_release_does_not_remove_current_coordinator
    stale = @store.acquire_coordinator("worker-stale", ttl: 1)
    @store.redis.del(@store.keys.coordinator_lock)
    current = @store.acquire_coordinator("worker-current", ttl: 1)

    refute @store.release_coordinator(stale)
    assert_equal current.token, @store.redis.get(@store.keys.coordinator_lock)
  end

  def test_expired_ready_job_is_skipped_at_reservation
    jid = @store.enqueue(
      job_class: "ExpiredJob",
      args: [],
      queue: "default",
      expires_at: @store.redis_time - 1
    )

    assert_nil @store.reserve(queue: "default", process_id: "worker-1")
    assert_equal "expired", @store.job(jid).fetch("state")
    assert_equal 0, @store.queue_size("default")
    assert_equal 0, @store.queue_size("default", job_class: "ExpiredJob")
    event = @store.recent_events(limit: 1).first
    assert_equal "expired", event.fetch("type")
    assert_equal jid, event.fetch("jid")

    replacement = @store.enqueue(job_class: "ExpiredJob", args: [], queue: "default")
    refute_equal jid, replacement
  end

  def test_cancel_removes_ready_scheduled_and_retrying_jobs
    ready_jid = @store.enqueue(job_class: "ReadyCancelJob", args: [], queue: "ready")
    scheduled_jid = @store.enqueue(
      job_class: "ScheduledCancelJob",
      args: [],
      queue: "scheduled",
      at: @store.redis_time + 600
    )
    retry_jid = @store.enqueue(job_class: "RetryCancelJob", args: [], queue: "retry", max_retries: 1)
    retry_reservation = @store.reserve(queue: "retry", process_id: "retry-worker")
    @store.fail(retry_reservation, RuntimeError.new("retry"), process_id: "retry-worker")

    assert_equal :cancelled, @store.cancel(ready_jid)
    assert_equal :cancelled, @store.cancel(scheduled_jid)
    assert_equal :cancelled, @store.cancel(retry_jid)

    assert_equal 0, @store.queue_size("ready")
    assert_equal 0, @store.queue_size("ready", job_class: "ReadyCancelJob")
    assert_equal 0, @store.scheduled_size(job_class: "ScheduledCancelJob")
    assert_equal 0, @store.retry_size(job_class: "RetryCancelJob")
    [ready_jid, scheduled_jid, retry_jid].each do |jid|
      assert_equal "cancelled", @store.job(jid).fetch("state")
      assert @store.job(jid).key?("cancelled_at")
    end

    refute_equal ready_jid, @store.enqueue(job_class: "ReadyCancelJob", args: [], queue: "ready")
  end

  def test_running_job_cancellation_is_acknowledged_by_its_reservation
    jid = @store.enqueue(job_class: "RunningCancelJob", args: [], queue: "default")
    reservation = @store.reserve(queue: "default", process_id: "worker-1")

    assert_equal :cancel_requested, @store.cancel(jid)
    assert_equal :cancel_requested, @store.cancel(jid)
    assert @store.cancel_requested?(jid)
    assert_equal "reserved", @store.job(jid).fetch("state")
    assert_equal 1, @store.inflight_size("worker-1")

    @store.ack_cancelled(reservation, process_id: "worker-1")

    assert_equal "cancelled", @store.job(jid).fetch("state")
    assert_equal 0, @store.inflight_size("worker-1")
    assert_equal "cancelled", @store.attempts_for(jid).first.fetch("state")
    assert_equal 0, @store.busy_size(job_class: "RunningCancelJob")
  end

  def test_cancel_is_safe_for_missing_and_terminal_jobs
    assert_equal :missing, @store.cancel("missing")

    jid = @store.enqueue(job_class: "FinishedJob", args: [], queue: "default")
    reservation = @store.reserve(queue: "default", process_id: "worker-1")
    @store.ack(reservation, process_id: "worker-1")

    assert_equal :succeeded, @store.cancel(jid)
    assert_equal "succeeded", @store.job(jid).fetch("state")
  end

  def test_dead_job_can_be_manually_retried
    jid = @store.enqueue(job_class: "ManualRetryJob", args: [], queue: "default", max_retries: 0)
    reservation = @store.reserve(queue: "default", process_id: "worker-1")
    @store.fail(reservation, RuntimeError.new("dead"), process_id: "worker-1")

    assert_equal 1, @store.dead_size(job_class: "ManualRetryJob")
    assert_equal :retried, @store.retry_dead(jid)

    job = @store.job(jid)
    assert_equal "ready", job.fetch("state")
    assert_equal "0", job.fetch("retry_count")
    assert_equal "0", job.fetch("crash_count")
    refute job.key?("error_class")
    assert_equal 0, @store.dead_size(job_class: "ManualRetryJob")
    assert_equal 1, @store.queue_size("default", job_class: "ManualRetryJob")
    assert_equal :ready, @store.retry_dead(jid)
  end

  def test_dead_job_retry_is_blocked_by_an_equivalent_active_job
    dead_jid = @store.enqueue(job_class: "ReplacedDeadJob", args: [1], queue: "default", max_retries: 0)
    reservation = @store.reserve(queue: "default", process_id: "worker-1")
    @store.fail(reservation, RuntimeError.new("dead"), process_id: "worker-1")
    replacement = @store.enqueue(job_class: "ReplacedDeadJob", args: [1], queue: "default")

    refute_equal dead_jid, replacement
    assert_equal :duplicate, @store.retry_dead(dead_jid)
    assert_equal "dead", @store.job(dead_jid).fetch("state")
    assert_equal "ready", @store.job(replacement).fetch("state")
  end

  def test_delete_job_removes_state_indexes_and_attempt_history
    ready_jid = @store.enqueue(job_class: "DeleteReadyJob", args: [], queue: "ready")
    scheduled_jid = @store.enqueue(
      job_class: "DeleteScheduledJob",
      args: [],
      queue: "scheduled",
      at: @store.redis_time + 600
    )
    dead_jid = @store.enqueue(job_class: "DeleteDeadJob", args: [], queue: "dead", max_retries: 0)
    dead_reservation = @store.reserve(queue: "dead", process_id: "worker-dead")
    @store.fail(dead_reservation, RuntimeError.new("dead"), process_id: "worker-dead")
    attempt_id = @store.attempts_for(dead_jid).first.fetch("attempt_id")

    assert_equal :deleted, @store.delete_job(ready_jid)
    assert_equal :deleted, @store.delete_job(scheduled_jid)
    assert_equal :deleted, @store.delete_job(dead_jid)

    assert_nil @store.job(ready_jid)
    assert_nil @store.job(scheduled_jid)
    assert_nil @store.job(dead_jid)
    assert_equal 0, @store.queue_size("ready")
    assert_equal 0, @store.scheduled_size(job_class: "DeleteScheduledJob")
    assert_equal 0, @store.dead_size(job_class: "DeleteDeadJob")
    assert_empty @store.redis.hgetall(@store.keys.attempt(attempt_id))
    assert_equal :missing, @store.delete_job(dead_jid)
  end

  def test_running_job_cannot_be_deleted
    jid = @store.enqueue(job_class: "BusyDeleteJob", args: [], queue: "default")
    @store.reserve(queue: "default", process_id: "worker-1")

    assert_equal :busy, @store.delete_job(jid)
    assert_equal "reserved", @store.job(jid).fetch("state")
    assert_equal 1, @store.inflight_size("worker-1")
  end

  private

  def orphan_once(jid, process_id)
    @store.register_process(process_id)
    reservation = @store.reserve(queue: "default", process_id:)
    assert_equal jid, reservation.jid
    @store.redis.zadd(@store.keys.processes, 0, process_id)
    @store.reap_dead_processes
  end
end
