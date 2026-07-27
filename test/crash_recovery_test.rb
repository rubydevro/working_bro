# frozen_string_literal: true

require_relative "test_helper"
require "rbconfig"

class CrashRecoveryTest < WorkingBroTestCase
  def test_sigkill_does_not_lose_reserved_job
    jid = @store.enqueue(job_class: "SlowCrashJob", args: [], queue: "default")
    fixture = File.expand_path("fixtures/crashing_worker.rb", __dir__)
    @child_pid = Process.spawn(
      { "WB_TEST_REDIS_URL" => RedisTestServer.url },
      RbConfig.ruby,
      "-I#{File.expand_path("../lib", __dir__)}",
      fixture,
      out: File::NULL,
      err: File::NULL
    )

    Timeout.timeout(3) do
      sleep 0.01 until @store.job(jid).fetch("state") == "reserved"
    end
    process_id = @store.job(jid).fetch("process_id")

    Process.kill("KILL", @child_pid)
    Process.wait(@child_pid)
    @child_pid = nil
    sleep 0.15

    result = @store.reap_dead_processes

    assert_equal 1, result.fetch(:recovered)
    assert_equal "ready", @store.job(jid).fetch("state")
    assert_equal "1", @store.job(jid).fetch("crash_count")
    assert_equal 0, @store.inflight_size(process_id)
    assert_equal 1, @store.queue_size("default")
  ensure
    if @child_pid
      begin
        Process.kill("KILL", @child_pid)
        Process.wait(@child_pid)
      rescue Errno::ESRCH, Errno::ECHILD
        nil
      end
    end
  end
end
