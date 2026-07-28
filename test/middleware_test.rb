# frozen_string_literal: true

require_relative "test_helper"

class MiddlewareProbeJob
  include WorkingBro::Job

  class << self
    attr_accessor :performed
  end

  def perform(*arguments)
    self.class.performed = arguments
  end
end

class MiddlewareFailureJob
  include WorkingBro::Job

  def perform
    raise "middleware failure"
  end
end

class RecordingClientMiddleware
  def initialize(events)
    @events = events
  end

  def call(job_class, args, options)
    @events << [:client_before, job_class.name, args.dup]
    result = yield(job_class, args + ["from-client-middleware"], options.merge("queue" => "middleware"))
    @events << [:client_after, result]
    result
  end
end

class RecordingServerMiddleware
  def initialize(events)
    @events = events
  end

  def call(reservation)
    @events << [:server_before, reservation.jid]
    result = yield(reservation)
    @events << [:server_after, reservation.jid]
    result
  end
end

class MiddlewareTest < WorkingBroTestCase
  def setup
    super
    WorkingBro.instance_variable_set(:@store, @store)
    WorkingBro.configuration.client_middleware.clear
  end

  def teardown
    WorkingBro.configuration.client_middleware.clear
    WorkingBro.instance_variable_set(:@store, nil)
    super
  end

  def test_client_middleware_wraps_and_can_transform_enqueue
    events = []
    WorkingBro.configuration.client_middleware.add(RecordingClientMiddleware, events)

    jid = MiddlewareProbeJob.perform_async("original")
    job = @store.job(jid)

    assert_equal "middleware", job.fetch("queue")
    assert_equal ["original", "from-client-middleware"], job.fetch("args")
    assert_equal :client_before, events.first.first
    assert_equal [:client_after, jid], events.last
  end

  def test_server_middleware_wraps_job_execution_in_order
    events = []
    MiddlewareProbeJob.performed = nil
    @store.configuration.server_middleware.add(RecordingServerMiddleware, events)
    @store.configuration.concurrency = 1
    @store.configuration.queues = ["default"]
    @store.configuration.coordinator = false
    @store.configuration.poll_interval = 0.01
    jid = @store.enqueue(job_class: "MiddlewareProbeJob", args: ["server"], queue: "default")
    worker = WorkingBro::Worker.new(configuration: @store.configuration, store: @store)
    thread = Thread.new { worker.start }

    Timeout.timeout(2) do
      sleep 0.01 until @store.job(jid).fetch("state") == "succeeded"
    end

    assert_equal ["server"], MiddlewareProbeJob.performed
    assert_equal [[:server_before, jid], [:server_after, jid]], events
  ensure
    worker&.stop(timeout: 1)
    thread&.join(1)
  end

  def test_lifecycle_callbacks_receive_startup_error_death_and_shutdown
    events = []
    @store.configuration.callbacks.add(:startup) { |payload| events << [:startup, payload.fetch(:process_id)] }
    @store.configuration.callbacks.add(:error) { |payload| events << [:error, payload.fetch(:error).message] }
    @store.configuration.callbacks.add(:death) { |payload| events << [:death, payload.fetch(:outcome)] }
    @store.configuration.callbacks.add(:shutdown) { |payload| events << [:shutdown, payload.fetch(:process_id)] }
    @store.configuration.callbacks.add(:startup) { raise "callback failure must be isolated" }
    @store.configuration.concurrency = 1
    @store.configuration.queues = ["default"]
    @store.configuration.coordinator = false
    @store.configuration.poll_interval = 0.01
    jid = @store.enqueue(job_class: "MiddlewareFailureJob", args: [], queue: "default", max_retries: 0)
    worker = WorkingBro::Worker.new(configuration: @store.configuration, store: @store)
    thread = Thread.new { worker.start }

    Timeout.timeout(2) do
      sleep 0.01 until @store.job(jid).fetch("state") == "dead"
    end
    worker.stop(timeout: 1)
    thread.join(1)

    assert_equal %i[startup error death shutdown], events.map(&:first)
    assert_equal "middleware failure", events.find { |event| event.first == :error }.last
    assert_equal :dead, events.find { |event| event.first == :death }.last
  ensure
    worker&.stop(timeout: 1)
    thread&.join(1)
  end

  def test_recovery_callback_fires_when_leader_recovers_an_orphan
    recoveries = []
    @store.configuration.callbacks.add(:recovery) { |payload| recoveries << payload }
    @store.configuration.concurrency = 1
    @store.configuration.queues = ["other"]
    @store.configuration.poll_interval = 0.01
    @store.configuration.reaper_interval = 0.01
    @store.configuration.coordinator_lease_ttl = 0.1
    @store.register_process("orphan")
    jid = @store.enqueue(job_class: "MiddlewareProbeJob", args: [], queue: "default")
    @store.reserve(queue: "default", process_id: "orphan")
    @store.redis.zadd(@store.keys.processes, 0, "orphan")
    worker = WorkingBro::Worker.new(configuration: @store.configuration, store: @store)
    thread = Thread.new { worker.start }

    Timeout.timeout(2) { sleep 0.01 until recoveries.any? }

    assert_equal 1, recoveries.first.fetch(:recovered)
    assert_equal "ready", @store.job(jid).fetch("state")
  ensure
    worker&.stop(timeout: 1)
    thread&.join(1)
  end
end
