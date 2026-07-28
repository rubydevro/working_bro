# frozen_string_literal: true

require_relative "test_helper"
require "active_record"
require "active_job"
require "active_job/queue_adapters/working_bro_adapter"

class OutboxProbeJob
  include WorkingBro::Job

  class << self
    attr_accessor :performed
  end

  def perform(value)
    self.class.performed = value
  end
end

class OutboxActiveJob < ActiveJob::Base
  queue_as :outbox

  def perform(value)
    value
  end
end

class OutboxTest < WorkingBroTestCase
  def setup
    super
    @database_directory = Dir.mktmpdir("working-bro-outbox")
    @database_path = File.join(@database_directory, "outbox.sqlite3")
    ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: @database_path, pool: 5)
    ActiveRecord::Schema.verbose = false
    ActiveRecord::Schema.define do
      create_table :working_bro_outbox_entries, force: true do |table|
        table.string :jid, null: false
        table.string :unique_signature
        table.text :payload, null: false
        table.datetime :available_at, null: false
        table.integer :attempts, null: false, default: 0
        table.text :last_error
        table.datetime :locked_at
        table.string :locked_by
        table.timestamps null: false
      end
      add_index :working_bro_outbox_entries, :jid, unique: true
      add_index :working_bro_outbox_entries, :unique_signature, unique: true
      add_index :working_bro_outbox_entries, [:available_at, :locked_at]
    end

    @global_configuration = WorkingBro.configuration
    @previous_outbox_values = {
      outbox_enabled: @global_configuration.outbox_enabled,
      outbox_table_name: @global_configuration.outbox_table_name,
      outbox_poll_interval: @global_configuration.outbox_poll_interval,
      outbox_retry_delay: @global_configuration.outbox_retry_delay
    }
    @global_configuration.outbox_enabled = true
    @global_configuration.outbox_table_name = "working_bro_outbox_entries"
    @global_configuration.outbox_poll_interval = 0.01
    @global_configuration.outbox_retry_delay = 0.01
    @store.configuration.outbox_enabled = true
    @store.configuration.outbox_table_name = "working_bro_outbox_entries"
    @store.configuration.outbox_poll_interval = 0.01
    @store.configuration.outbox_retry_delay = 0.01
    WorkingBro::Outbox.reset_entry_class!
    WorkingBro.instance_variable_set(:@store, @store)
    @previous_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :working_bro
  end

  def teardown
    ActiveJob::Base.queue_adapter = @previous_adapter
    @previous_outbox_values.each do |attribute, value|
      @global_configuration.public_send("#{attribute}=", value)
    end
    WorkingBro::Outbox.reset_entry_class!
    WorkingBro.instance_variable_set(:@store, nil)
    ActiveRecord::Base.connection_handler.clear_all_connections!
    FileUtils.remove_entry(@database_directory) if File.exist?(@database_directory)
    super
  end

  def test_transaction_rollback_removes_outbox_entry_without_touching_redis
    jid = nil
    ActiveRecord::Base.transaction do
      jid = WorkingBro::Client.push("OutboxProbeJob", ["rolled back"], queue: "outbox")
      assert_equal 1, WorkingBro::Outbox.pending_count
      raise ActiveRecord::Rollback
    end

    assert_equal 0, WorkingBro::Outbox.pending_count
    assert_nil @store.job(jid)
    assert_equal 0, @store.queue_size("outbox")
  end

  def test_active_job_enqueue_rolls_back_with_the_application_transaction
    active_job = nil
    ActiveRecord::Base.transaction do
      active_job = OutboxActiveJob.perform_later("rolled back")
      assert_equal active_job.job_id, active_job.provider_job_id
      assert_equal 1, WorkingBro::Outbox.pending_count
      raise ActiveRecord::Rollback
    end

    assert_equal 0, WorkingBro::Outbox.pending_count
    assert_nil @store.job(active_job.provider_job_id)
  end

  def test_committed_entry_is_dispatched_to_redis
    jid = ActiveRecord::Base.transaction do
      WorkingBro::Client.push("OutboxProbeJob", ["committed"], queue: "outbox")
    end

    assert_nil @store.job(jid)
    assert_equal 1, WorkingBro::Outbox.pending_count

    result = WorkingBro::Outbox.dispatch_batch(
      store: @store,
      configuration: @store.configuration,
      worker_id: "dispatcher-1"
    )

    assert_equal({ dispatched: 1, failed: 0 }, result)
    assert_equal 0, WorkingBro::Outbox.pending_count
    assert_equal ["committed"], @store.job(jid).fetch("args")
    assert_operator @store.job(jid).fetch("outbox_latency").to_f, :>=, 0
  end

  def test_duplicate_outbox_enqueue_is_idempotent_and_conflicts_are_rejected
    jid = "outbox-idempotent"
    2.times do
      assert_equal jid, WorkingBro::Client.push(
        "OutboxProbeJob",
        [1],
        queue: "outbox",
        jid:
      )
    end
    assert_equal 1, WorkingBro::Outbox.pending_count

    assert_raises(WorkingBro::InvalidJob) do
      WorkingBro::Client.push("OutboxProbeJob", [2], queue: "outbox", jid:)
    end
  end

  def test_same_job_and_arguments_share_one_pending_outbox_entry
    first = WorkingBro::Client.push("OutboxProbeJob", [{ "b" => 2, "a" => 1 }], queue: "outbox")
    duplicate = WorkingBro::Client.push("OutboxProbeJob", [{ "a" => 1, "b" => 2 }], queue: "other")

    assert_equal first, duplicate
    assert_equal 1, WorkingBro::Outbox.pending_count
  end

  def test_outbox_returns_existing_redis_job_for_an_active_duplicate
    @global_configuration.outbox_enabled = false
    first = WorkingBro::Client.push("OutboxProbeJob", ["active"], queue: "outbox")
    @global_configuration.outbox_enabled = true

    duplicate = WorkingBro::Client.push("OutboxProbeJob", ["active"], queue: "other")

    assert_equal first, duplicate
    assert_equal 0, WorkingBro::Outbox.pending_count
  end

  def test_redis_failure_retains_entry_with_retry_metadata
    jid = WorkingBro::Client.push("OutboxProbeJob", ["retry"], queue: "outbox")
    failing_store = Object.new
    def failing_store.enqueue(**)
      raise Redis::CannotConnectError, "redis unavailable"
    end

    result = WorkingBro::Outbox.dispatch_batch(
      store: failing_store,
      configuration: @store.configuration,
      worker_id: "dispatcher-failure"
    )
    entry = outbox_entry

    assert_equal({ dispatched: 0, failed: 1 }, result)
    assert_equal 1, WorkingBro::Outbox.pending_count
    assert_equal 1, entry.attempts
    assert_match(/Redis::CannotConnectError/, entry.last_error)
    assert_nil entry.locked_at
    assert_nil entry.locked_by
    assert_operator entry.available_at, :>, entry.created_at

    entry.update!(available_at: Time.at(0).utc)
    success = WorkingBro::Outbox.dispatch_batch(
      store: @store,
      configuration: @store.configuration,
      worker_id: "dispatcher-retry"
    )
    assert_equal({ dispatched: 1, failed: 0 }, success)
    assert_equal ["retry"], @store.job(jid).fetch("args")
  end

  def test_redis_success_followed_by_unknown_result_is_safe_to_retry
    jid = WorkingBro::Client.push("OutboxProbeJob", ["once"], queue: "outbox")
    ambiguous_store = Class.new do
      def initialize(store)
        @store = store
      end

      def enqueue(**attributes)
        @store.enqueue(**attributes)
        raise "connection lost after Redis committed"
      end
    end.new(@store)

    failed = WorkingBro::Outbox.dispatch_batch(
      store: ambiguous_store,
      configuration: @store.configuration,
      worker_id: "dispatcher-ambiguous"
    )
    assert_equal({ dispatched: 0, failed: 1 }, failed)
    assert_equal 1, @store.queue_size("outbox")

    outbox_entry.update!(available_at: Time.at(0).utc)
    retried = WorkingBro::Outbox.dispatch_batch(
      store: @store,
      configuration: @store.configuration,
      worker_id: "dispatcher-retry"
    )

    assert_equal({ dispatched: 1, failed: 0 }, retried)
    assert_equal 0, WorkingBro::Outbox.pending_count
    assert_equal 1, @store.queue_size("outbox")
    metric = @store.minute_metrics(minutes: 1, queues: ["outbox"]).first
    assert_equal 1, metric.fetch("enqueued")
    assert_equal jid, @store.queued_jobs("outbox").first.fetch("jid")
  end

  def test_worker_dispatches_and_executes_committed_outbox_jobs
    OutboxProbeJob.performed = nil
    @store.configuration.concurrency = 1
    @store.configuration.queues = ["outbox"]
    @store.configuration.coordinator = false
    @store.configuration.poll_interval = 0.01
    jid = WorkingBro::Client.push("OutboxProbeJob", ["worked"], queue: "outbox")
    worker = WorkingBro::Worker.new(configuration: @store.configuration, store: @store)
    thread = Thread.new { worker.start }

    Timeout.timeout(3) do
      sleep 0.01 until OutboxProbeJob.performed == "worked"
    end

    assert_equal "succeeded", @store.job(jid).fetch("state")
    assert_equal 0, WorkingBro::Outbox.pending_count
  ensure
    worker&.stop(timeout: 1)
    thread&.join(1)
  end

  def test_fresh_claim_is_not_stolen_but_stale_claim_is_recovered
    jid = WorkingBro::Client.push("OutboxProbeJob", ["locked"], queue: "outbox")
    entry = outbox_entry
    entry.update!(locked_at: Time.now.utc, locked_by: "other-dispatcher")

    ignored = WorkingBro::Outbox.dispatch_batch(
      store: @store,
      configuration: @store.configuration,
      worker_id: "new-dispatcher"
    )
    assert_equal({ dispatched: 0, failed: 0 }, ignored)
    assert_nil @store.job(jid)

    entry.update!(locked_at: Time.now.utc - (@store.configuration.outbox_lock_timeout + 1))
    recovered = WorkingBro::Outbox.dispatch_batch(
      store: @store,
      configuration: @store.configuration,
      worker_id: "new-dispatcher"
    )

    assert_equal({ dispatched: 1, failed: 0 }, recovered)
    assert_equal ["locked"], @store.job(jid).fetch("args")
  end

  private

  def outbox_entry
    WorkingBro::Outbox.const_get(:Entry, false).first
  end
end
