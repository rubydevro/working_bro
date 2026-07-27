# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "socket"
require "tmpdir"
require "timeout"
require "working_bro"

module RedisTestServer
  class << self
    attr_reader :url

    def start
      socket = TCPServer.new("127.0.0.1", 0)
      port = socket.addr[1]
      socket.close
      @directory = Dir.mktmpdir("working-bro-redis")
      @pid = Process.spawn(
        "redis-server",
        "--bind", "127.0.0.1",
        "--port", port.to_s,
        "--dir", @directory,
        "--save", "",
        "--appendonly", "no",
        "--loglevel", "warning",
        out: File::NULL,
        err: File::NULL
      )
      @url = "redis://127.0.0.1:#{port}/15"
      wait_until_ready
    end

    def stop
      Process.kill("TERM", @pid) if @pid
      Process.wait(@pid) if @pid
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    ensure
      FileUtils.remove_entry(@directory) if @directory && File.exist?(@directory)
    end

    private

    def wait_until_ready
      Timeout.timeout(5) do
        loop do
          Redis.new(url: @url).tap(&:ping).close
          break
        rescue Redis::CannotConnectError
          sleep 0.02
        end
      end
    end
  end
end

RedisTestServer.start
Minitest.after_run { RedisTestServer.stop }

class WorkingBroTestCase < Minitest::Test
  def setup
    configuration = WorkingBro::Configuration.new
    configuration.redis_url = RedisTestServer.url
    configuration.namespace = "wb_test"
    configuration.heartbeat_interval = 0.01
    configuration.dead_after = 0.1
    configuration.reaper_interval = 0.02
    configuration.history_retention = 60
    configuration.validate!
    @store = WorkingBro::Store.new(configuration)
    @store.redis.flushdb
  end

  def teardown
    @store.close
  end
end
