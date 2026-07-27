# frozen_string_literal: true

require "logger"

module WorkingBro
  class Configuration
    attr_accessor :redis_url, :namespace, :queues, :concurrency, :poll_interval,
      :heartbeat_interval, :dead_after, :reaper_interval, :max_crashes,
      :history_retention, :metrics_retention, :logger, :coordinator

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
      @history_retention = 86_400
      @metrics_retention = 7 * 86_400
      @logger = Logger.new($stdout)
      @coordinator = true
    end

    def validate!
      raise ArgumentError, "namespace must contain only letters, numbers, underscores, or hyphens" unless namespace.match?(/\A[\w-]+\z/)
      raise ArgumentError, "concurrency must be positive" unless concurrency.positive?
      raise ArgumentError, "queues cannot be empty" if queues.empty?
      raise ArgumentError, "dead_after must exceed heartbeat_interval" unless dead_after > heartbeat_interval
      raise ArgumentError, "max_crashes must be positive" unless max_crashes.positive?
      raise ArgumentError, "metrics_retention must be positive" unless metrics_retention.positive?
      self
    end
  end
end
