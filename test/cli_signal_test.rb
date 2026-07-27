# frozen_string_literal: true

require_relative "test_helper"
require "rbconfig"

class CliSignalTest < WorkingBroTestCase
  def test_cli_logs_to_stdout_and_exits_on_one_interrupt
    library_path = File.expand_path("../lib", __dir__)
    executable = File.expand_path("../exe/working_bro", __dir__)
    environment = File.expand_path("fixtures/cli_environment.rb", __dir__)
    reader, writer = IO.pipe
    @child_pid = Process.spawn(
      { "WB_TEST_REDIS_URL" => RedisTestServer.url },
      RbConfig.ruby,
      "-I#{library_path}",
      executable,
      "-r",
      environment,
      out: writer,
      err: writer
    )
    writer.close

    Timeout.timeout(3) do
      sleep 0.01 until @store.redis.zcard(@store.keys.processes).positive?
    end
    Process.kill("INT", @child_pid)
    Timeout.timeout(3) { Process.wait(@child_pid) }
    status = $?
    @child_pid = nil
    output = reader.read

    assert status.success?, output
    assert_includes output, "WorkingBro booted"
    assert_includes output, "WorkingBro shutdown requested"
    assert_includes output, "WorkingBro stopped"
  ensure
    writer&.close unless writer&.closed?
    reader&.close unless reader&.closed?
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
