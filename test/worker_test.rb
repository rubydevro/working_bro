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
end
