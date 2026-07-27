# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"

class CliLoadingTest < Minitest::Test
  def test_cli_loads_adapter_after_active_job_becomes_available
    library_path = File.expand_path("../lib", __dir__)
    script = <<~RUBY
      require "working_bro"
      require "working_bro/cli"
      abort "adapter loaded too early" if defined?(ActiveJob::QueueAdapters::WorkingBroAdapter)
      require "active_job"
      WorkingBro::CLI.new([]).send(:load_framework_integrations)
      abort "adapter missing" unless defined?(ActiveJob::QueueAdapters::WorkingBroAdapter)
    RUBY

    _output, error, status = Open3.capture3(
      RbConfig.ruby,
      "-I#{library_path}",
      "-e",
      script
    )

    assert status.success?, error
  end
end
