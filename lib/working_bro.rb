# frozen_string_literal: true

require "json"
require "securerandom"
require "digest"
require "redis"

require_relative "working_bro/version"
require_relative "working_bro/middleware"
require_relative "working_bro/configuration"
require_relative "working_bro/keys"
require_relative "working_bro/job_signature"
require_relative "working_bro/store"
require_relative "working_bro/outbox"
require_relative "working_bro/client"
require_relative "working_bro/job"
require_relative "working_bro/active_job_wrapper"
require_relative "working_bro/worker"

module WorkingBro
  class Error < StandardError; end
  class ConfigurationError < Error; end
  class InvalidJob < Error; end
  class StaleReservation < Error; end
  class StaleCoordinatorLease < Error; end
  class JobCancelled < Error; end

  class << self
    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield configuration
      configuration.validate!
      reset_store!
    end

    def store
      @store ||= Store.new(configuration)
    end

    def reset_store!
      @store&.close
      @store = nil
    end

    def logger
      configuration.logger
    end

    def cancelled?
      context = Thread.current[:working_bro_job_context]
      context ? context.fetch(:store).cancel_requested?(context.fetch(:jid)) : false
    end

    def check_cancelled!
      raise JobCancelled, "job cancellation requested" if cancelled?
    end
  end
end

require_relative "working_bro/railtie" if defined?(Rails::Railtie)
