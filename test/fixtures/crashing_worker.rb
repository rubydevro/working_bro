# frozen_string_literal: true

require "working_bro"

WorkingBro.configure do |config|
  config.redis_url = ENV.fetch("WB_TEST_REDIS_URL")
  config.namespace = "wb_test"
  config.queues = ["default"]
  config.concurrency = 1
  config.poll_interval = 0.01
  config.heartbeat_interval = 0.02
  config.dead_after = 0.1
  config.coordinator = false
end

class SlowCrashJob
  include WorkingBro::Job

  def perform
    sleep 30
  end
end

WorkingBro::Worker.new.start
