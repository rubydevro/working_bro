# frozen_string_literal: true

require "logger"

module WorkingBro
  class Configuration
    attr_accessor :redis_url, :namespace, :queues, :concurrency, :poll_interval,
      :heartbeat_interval, :dead_after, :reaper_interval, :max_crashes,
      :crash_window, :history_retention, :metrics_retention,
      :outbox_enabled, :outbox_table_name, :outbox_poll_interval,
      :outbox_batch_size, :outbox_lock_timeout, :outbox_retry_delay,
      :coordinator_lease_ttl, :client_middleware, :server_middleware,
      :callbacks, :sensitive_argument_keys, :argument_filter,
      :shutdown_timeout, :release_id, :environment, :process_metadata,
      :health_outbox_max_age, :logger, :coordinator

    def initialize
      @redis_url = ENV.fetch("WORKING_BRO_REDIS_URL", "redis://127.0.0.1:6379/0")
      @namespace = ENV.fetch("WORKING_BRO_NAMESPACE", "wb")
      @queues = ["default"]
      @concurrency = Integer(ENV.fetch("WORKING_BRO_CONCURRENCY", 5))
      @poll_interval = 0.1
      @heartbeat_interval = 5.0
      @dead_after = 30.0
      @reaper_interval = 10.0
      @max_crashes = 3
      @crash_window = 24 * 60 * 60
      @history_retention = 86_400
      @metrics_retention = 7 * 86_400
      @outbox_enabled = false
      @outbox_table_name = "working_bro_outbox_entries"
      @outbox_poll_interval = 1.0
      @outbox_batch_size = 100
      @outbox_lock_timeout = 60.0
      @outbox_retry_delay = 5.0
      @coordinator_lease_ttl = 30.0
      @shutdown_timeout = 25.0
      @release_id = ENV["WORKING_BRO_RELEASE"]
      @environment = ENV["RAILS_ENV"] || ENV["RACK_ENV"]
      @process_metadata = {}
      @health_outbox_max_age = 300.0
      @client_middleware = MiddlewareChain.new
      @server_middleware = MiddlewareChain.new
      @callbacks = LifecycleCallbacks.new
      @sensitive_argument_keys = %w[
        password password_confirmation secret token access_token refresh_token
        api_key authorization
      ]
      @argument_filter = nil
      @logger = Logger.new($stdout)
      @coordinator = true
    end

    def validate!
      raise ArgumentError, "namespace must contain only letters, numbers, underscores, or hyphens" unless namespace.match?(/\A[\w-]+\z/)
      raise ArgumentError, "concurrency must be positive" unless concurrency.positive?
      raise ArgumentError, "queues cannot be empty" if queues.empty?
      raise ArgumentError, "dead_after must exceed heartbeat_interval" unless dead_after > heartbeat_interval
      raise ArgumentError, "max_crashes must be positive" unless max_crashes.positive?
      raise ArgumentError, "crash_window must be positive" unless crash_window.positive?
      raise ArgumentError, "metrics_retention must be positive" unless metrics_retention.positive?
      raise ArgumentError, "outbox_table_name cannot be empty" if outbox_table_name.to_s.empty?
      raise ArgumentError, "outbox_poll_interval must be positive" unless outbox_poll_interval.positive?
      raise ArgumentError, "outbox_batch_size must be positive" unless outbox_batch_size.positive?
      raise ArgumentError, "outbox_lock_timeout must be positive" unless outbox_lock_timeout.positive?
      raise ArgumentError, "outbox_retry_delay must be positive" unless outbox_retry_delay.positive?
      raise ArgumentError, "coordinator_lease_ttl must exceed reaper_interval" unless coordinator_lease_ttl > reaper_interval
      raise ArgumentError, "shutdown_timeout must be non-negative" unless shutdown_timeout >= 0
      raise ArgumentError, "health_outbox_max_age must be positive" unless health_outbox_max_age.positive?
      self
    end

    LifecycleCallbacks::EVENTS.each do |event|
      define_method("on_#{event}") do |&block|
        callbacks.add(event, &block)
      end
    end
  end
end
