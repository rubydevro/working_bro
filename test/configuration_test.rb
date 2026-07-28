# frozen_string_literal: true

require_relative "test_helper"

class ConfigurationTest < Minitest::Test
  def setup
    @configuration = WorkingBro::Configuration.new
    @configuration.logger = Logger.new(nil)
  end

  def test_validates_crash_window
    @configuration.crash_window = 0

    error = assert_raises(ArgumentError) { @configuration.validate! }
    assert_match(/crash_window/, error.message)
  end

  def test_validates_every_outbox_timing_and_size_setting
    {
      outbox_poll_interval: 0,
      outbox_batch_size: 0,
      outbox_lock_timeout: 0,
      outbox_retry_delay: 0
    }.each do |attribute, value|
      configuration = WorkingBro::Configuration.new
      configuration.public_send(:"#{attribute}=", value)

      error = assert_raises(ArgumentError) { configuration.validate! }
      assert_match(attribute.to_s, error.message)
    end
  end

  def test_coordinator_lease_must_outlive_a_reaper_interval
    @configuration.reaper_interval = 10
    @configuration.coordinator_lease_ttl = 10

    error = assert_raises(ArgumentError) { @configuration.validate! }
    assert_match(/coordinator_lease_ttl/, error.message)
  end

  def test_shutdown_and_health_thresholds_are_validated
    @configuration.shutdown_timeout = -1
    assert_raises(ArgumentError) { @configuration.validate! }

    @configuration.shutdown_timeout = 0
    @configuration.health_outbox_max_age = 0
    assert_raises(ArgumentError) { @configuration.validate! }
  end

  def test_callback_helpers_register_callbacks
    calls = []
    @configuration.on_death { |payload| calls << payload.fetch(:jid) }

    failures = @configuration.callbacks.fire(:death, jid: "job-1")

    assert_empty failures
    assert_equal ["job-1"], calls
  end
end
