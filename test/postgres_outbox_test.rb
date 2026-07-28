# frozen_string_literal: true

require_relative "test_helper"
require "active_record"

class PostgresOutboxTest < WorkingBroTestCase
  def setup
    super
    skip "set WORKING_BRO_POSTGRES_TEST_URL to run PostgreSQL outbox tests" unless ENV["WORKING_BRO_POSTGRES_TEST_URL"]

    ActiveRecord::Base.establish_connection(ENV.fetch("WORKING_BRO_POSTGRES_TEST_URL"))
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
    @store.configuration.outbox_enabled = true
    WorkingBro.configuration.outbox_enabled = true
    WorkingBro::Outbox.reset_entry_class!
    WorkingBro.instance_variable_set(:@store, @store)
  end

  def teardown
    if ENV["WORKING_BRO_POSTGRES_TEST_URL"]
      WorkingBro.configuration.outbox_enabled = false
      WorkingBro::Outbox.reset_entry_class!
      WorkingBro.instance_variable_set(:@store, nil)
      ActiveRecord::Base.connection_handler.clear_all_connections!
    end
    super
  end

  def test_skip_locked_dispatchers_claim_each_entry_once
    20.times { |index| WorkingBro::Client.push("PgJob", [index], queue: "postgres") }
    gate = Queue.new
    threads = 2.times.map do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          gate.pop
          WorkingBro::Outbox.dispatch_batch(
            store: @store,
            configuration: @store.configuration,
            worker_id: "pg-dispatcher-#{index}",
            limit: 20
          )
        end
      end
    end
    2.times { gate << true }
    results = threads.map(&:value)

    assert_equal 20, results.sum { |result| result.fetch(:dispatched) }
    assert_equal 0, WorkingBro::Outbox.pending_count
    assert_equal 20, @store.queue_size("postgres")
  end
end
