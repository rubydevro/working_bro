# frozen_string_literal: true

require_relative "test_helper"
require "active_job"
require "active_job/queue_adapters/working_bro_adapter"

class ActiveProbeJob < ActiveJob::Base
  queue_as :mailers

  class << self
    attr_accessor :performed
  end

  def perform(value)
    self.class.performed = value
  end
end

class ActiveJobAdapterTest < WorkingBroTestCase
  def setup
    super
    WorkingBro.instance_variable_set(:@store, @store)
    @previous_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :working_bro
  end

  def teardown
    ActiveJob::Base.queue_adapter = @previous_adapter
    WorkingBro.instance_variable_set(:@store, nil)
    super
  end

  def test_active_job_is_wrapped_and_enqueued
    active_job = ActiveProbeJob.perform_later("hello")
    stored = @store.job(active_job.provider_job_id)

    assert_equal active_job.job_id, active_job.provider_job_id
    assert_equal "WorkingBro::ActiveJobWrapper", stored.fetch("class")
    assert_equal "mailers", stored.fetch("queue")
    assert_equal "ActiveProbeJob", stored.fetch("args").first.fetch("job_class")
    metric = @store.minute_metrics(minutes: 1, queues: ["mailers"]).first
    assert_equal 1, metric.fetch("enqueued")
  end

  def test_worker_executes_serialized_active_job
    ActiveProbeJob.performed = nil
    active_job = ActiveProbeJob.perform_later("executed")
    @store.configuration.concurrency = 1
    @store.configuration.queues = ["mailers"]
    @store.configuration.coordinator = false
    @store.configuration.poll_interval = 0.01
    worker = WorkingBro::Worker.new(configuration: @store.configuration, store: @store)
    thread = Thread.new { worker.start }

    Timeout.timeout(2) do
      sleep 0.01 until @store.job(active_job.provider_job_id).fetch("state") == "succeeded"
    end

    assert_equal "executed", ActiveProbeJob.performed
  ensure
    worker&.stop(timeout: 1)
    thread&.join(1)
  end

  def test_same_active_job_class_and_application_arguments_are_unique
    first = ActiveProbeJob.perform_later("same")
    second = ActiveProbeJob.perform_later("same")

    assert_equal first.provider_job_id, second.provider_job_id
    refute_equal second.job_id, second.provider_job_id
    assert_equal 1, @store.queue_size("mailers")
  end
end
