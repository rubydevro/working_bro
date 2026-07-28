# frozen_string_literal: true

require_relative "test_helper"

class WorkerProbeJob
  include WorkingBro::Job

  class << self
    attr_accessor :performed
  end

  def perform(value)
    self.class.performed = value
  end
end

class CancellableProbeJob
  include WorkingBro::Job

  class << self
    attr_accessor :started, :finished
  end

  def perform
    self.class.started = true
    200.times do
      WorkingBro.check_cancelled!
      sleep 0.005
    end
    self.class.finished = true
  end
end

class ShutdownProbeJob
  include WorkingBro::Job
  class << self
    attr_accessor :started
  end
  def perform
    self.class.started = true
    sleep 5
  end
end

class RetryPolicyProbeJob
  include WorkingBro::Job
  job_options retry: 5, backtrace: 1
  discard_on ArgumentError
  retry_delay { |_attempt, _error| 0 }
  retries_exhausted { |reservation, _error| self.exhausted_jid = reservation.jid }
  class << self
    attr_accessor :exhausted_jid
  end
  def perform
    raise ArgumentError, "do not retry"
  end
end

class WorkerTest < WorkingBroTestCase
  def test_worker_executes_and_acknowledges_a_job
    WorkerProbeJob.performed = nil
    @store.configuration.concurrency = 1
    @store.configuration.queues = ["default"]
    @store.configuration.coordinator = false
    @store.configuration.poll_interval = 0.01
    jid = @store.enqueue(job_class: "WorkerProbeJob", args: ["done"], queue: "default")
    worker = WorkingBro::Worker.new(configuration: @store.configuration, store: @store)
    thread = Thread.new { worker.start }

    Timeout.timeout(2) do
      sleep 0.01 until @store.job(jid).fetch("state") == "succeeded"
    end

    assert_equal "done", WorkerProbeJob.performed
    assert_equal "succeeded", @store.job(jid).fetch("state")
  ensure
    worker&.stop(timeout: 1)
    thread&.join(1)
  end

  def test_worker_cooperatively_cancels_a_running_job_without_retry
    CancellableProbeJob.started = false
    CancellableProbeJob.finished = false
    @store.configuration.concurrency = 1
    @store.configuration.queues = ["default"]
    @store.configuration.coordinator = false
    @store.configuration.poll_interval = 0.01
    jid = @store.enqueue(job_class: "CancellableProbeJob", args: [], queue: "default", max_retries: 3)
    worker = WorkingBro::Worker.new(configuration: @store.configuration, store: @store)
    thread = Thread.new { worker.start }

    Timeout.timeout(2) { sleep 0.01 until CancellableProbeJob.started }
    assert_equal :cancel_requested, @store.cancel(jid)
    Timeout.timeout(2) { sleep 0.01 until @store.job(jid).fetch("state") == "cancelled" }

    refute CancellableProbeJob.finished
    assert_equal "0", @store.job(jid).fetch("retry_count")
    assert_equal "cancelled", @store.attempts_for(jid).first.fetch("state")
    metric = @store.minute_metrics(minutes: 1, queues: ["default"]).first
    assert_equal 0, metric.fetch("failure")
  ensure
    worker&.stop(timeout: 1)
    thread&.join(1)
  end

  def test_shutdown_deadline_leaves_running_job_for_recovery
    ShutdownProbeJob.started = false
    @store.configuration.concurrency = 1
    @store.configuration.queues = ["shutdown"]
    @store.configuration.coordinator = false
    @store.configuration.poll_interval = 0.01
    @store.configuration.shutdown_timeout = 0.01
    jid = @store.enqueue(job_class: "ShutdownProbeJob", args: [], queue: "shutdown")
    worker = WorkingBro::Worker.new(configuration: @store.configuration, store: @store)
    thread = Thread.new { worker.start }
    Timeout.timeout(2) { sleep 0.01 until ShutdownProbeJob.started }

    worker.stop
    thread.join(1)

    assert_equal "reserved", @store.job(jid).fetch("state")
    assert_equal 1, @store.inflight_size(worker.process_id)
    assert_equal "stopping", @store.redis.hget(@store.keys.process(worker.process_id), "status")
  end

  def test_job_retry_policy_discards_and_calls_exhaustion_hook
    RetryPolicyProbeJob.exhausted_jid = nil
    @store.configuration.concurrency = 1
    @store.configuration.queues = ["policy"]
    @store.configuration.coordinator = false
    @store.configuration.poll_interval = 0.01
    jid = @store.enqueue(
      job_class: "RetryPolicyProbeJob", args: [], queue: "policy",
      max_retries: 5, backtrace: 1
    )
    worker = WorkingBro::Worker.new(configuration: @store.configuration, store: @store)
    thread = Thread.new { worker.start }
    Timeout.timeout(2) { sleep 0.01 until @store.job(jid).fetch("state") == "dead" }

    assert_equal jid, RetryPolicyProbeJob.exhausted_jid
    assert_equal "non_retryable", @store.job(jid).fetch("exhausted_reason")
    assert_equal 1, JSON.parse(@store.job(jid).fetch("backtrace")).length
    process = @store.redis.hgetall(@store.keys.process(worker.process_id))
    assert_equal WorkingBro::VERSION, process.fetch("version")
    assert_equal JSON.generate(["policy"]), process.fetch("queues")
  ensure
    worker&.stop(timeout: 1)
    thread&.join(1)
  end
end
