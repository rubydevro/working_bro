# frozen_string_literal: true

require "optparse"

module WorkingBro
  class CLI
    def initialize(argv)
      @argv = argv.dup
      @options = { queues: [] }
    end

    def run
      parse!
      require_environment
      load_framework_integrations
      apply_options
      @worker = Worker.new
      install_signal_handlers
      run_worker
      0
    rescue OptionParser::ParseError, LoadError, ArgumentError => error
      warn "working_bro: #{error.message}"
      1
    end

    private

    def parse!
      OptionParser.new do |parser|
        parser.banner = "Usage: working_bro [options]"
        parser.on("-r", "--require PATH", "Require the Rails environment or boot file") { |value| @options[:require] = value }
        parser.on("-q", "--queue NAME[,WEIGHT]", "Queue name and optional weight (repeatable)") { |value| @options[:queues] << parse_queue(value) }
        parser.on("-c", "--concurrency COUNT", Integer, "Worker thread count") { |value| @options[:concurrency] = value }
        parser.on("-n", "--namespace NAME", "Redis key namespace (default: wb)") { |value| @options[:namespace] = value }
        parser.on("--[no-]coordinator", "Run scheduler and orphan reaper") { |value| @options[:coordinator] = value }
        parser.on("-v", "--version", "Print the version") do
          puts WorkingBro::VERSION
          exit 0
        end
      end.parse!(@argv)
    end

    def require_environment
      return unless @options[:require]

      require File.expand_path(@options[:require])
    end

    def apply_options
      WorkingBro.configure do |config|
        config.queues = @options[:queues] unless @options[:queues].empty?
        config.concurrency = @options[:concurrency] if @options[:concurrency]
        config.namespace = @options[:namespace] if @options[:namespace]
        config.coordinator = @options[:coordinator] unless @options[:coordinator].nil?
      end
    end

    def load_framework_integrations
      if defined?(ActiveJob::Base)
        require "active_job/queue_adapters/working_bro_adapter"
      end
    end

    def install_signal_handlers
      @quiet_requested = false
      @shutdown_requested = false
      Signal.trap("TSTP") { @quiet_requested = true }
      %w[INT TERM].each do |signal|
        Signal.trap(signal) { @shutdown_requested = true }
      end
    end

    def run_worker
      worker_thread = Thread.new { @worker.start }
      worker_thread.report_on_exception = false

      while worker_thread.alive?
        if @quiet_requested
          @quiet_requested = false
          @worker.quiet
        end
        if @shutdown_requested
          WorkingBro.logger.info("WorkingBro shutdown requested")
          @worker.stop
          break
        end
        sleep 0.1
      end

      worker_thread.value
    ensure
      @worker&.stop(timeout: 1) if worker_thread&.alive?
    end

    def parse_queue(value)
      name, weight = value.split(",", 2)
      weight ? [name, Integer(weight)] : name
    end
  end
end
