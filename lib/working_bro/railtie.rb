# frozen_string_literal: true

module WorkingBro
  class Railtie < Rails::Railtie
    initializer "working_bro.logger" do
      WorkingBro.configuration.logger = Rails.logger if Rails.respond_to?(:logger) && Rails.logger
    end

    initializer "working_bro.active_job" do
      require "active_job/queue_adapters/working_bro_adapter" if defined?(ActiveJob)
    end
  end
end
