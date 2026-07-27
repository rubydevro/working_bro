# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"

class CoreLoadingTest < Minitest::Test
  def test_active_job_wrapper_loads_without_loading_the_adapter
    library_path = File.expand_path("../lib", __dir__)
    script = <<~RUBY
      require "working_bro"
      abort "wrapper missing" unless defined?(WorkingBro::ActiveJobWrapper)
      abort "adapter loaded unexpectedly" if defined?(ActiveJob::QueueAdapters::WorkingBroAdapter)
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
