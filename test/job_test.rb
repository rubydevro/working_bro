# frozen_string_literal: true

require_relative "test_helper"

class ExampleDslJob
  include WorkingBro::Job
  job_options queue: "critical", retry: 3

  def perform(value)
    value
  end
end

class JobTest < WorkingBroTestCase
  def setup
    super
    WorkingBro.instance_variable_set(:@store, @store)
  end

  def teardown
    WorkingBro.instance_variable_set(:@store, nil)
    super
  end

  def test_job_dsl_enqueues
    jid = ExampleDslJob.perform_async("hello")
    job = @store.job(jid)

    assert_equal "ExampleDslJob", job.fetch("class")
    assert_equal "critical", job.fetch("queue")
    assert_equal ["hello"], job.fetch("args")
    assert_equal "3", job.fetch("max_retries")
  end

  def test_per_call_options
    jid = ExampleDslJob.set(queue: "bulk", retry: 1).perform_async(5)
    job = @store.job(jid)

    assert_equal "bulk", job.fetch("queue")
    assert_equal "1", job.fetch("max_retries")
  end

  def test_rejects_non_json_arguments
    assert_raises(WorkingBro::InvalidJob) do
      ExampleDslJob.perform_async(Object.new)
    end
  end

  def test_same_job_and_arguments_are_unique_while_active
    first = ExampleDslJob.perform_async(42)
    second = ExampleDslJob.perform_async(42)

    assert_equal first, second
    assert_equal 24, first.length
    assert_equal 1, @store.queue_size("critical")
  end

  def test_different_arguments_create_different_jobs
    first = ExampleDslJob.perform_async(42)
    second = ExampleDslJob.perform_async(43)

    refute_equal first, second
    assert_equal 2, @store.queue_size("critical")
  end
end
