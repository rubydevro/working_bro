# frozen_string_literal: true

require "socket"

module WorkingBro
  class Worker
    attr_reader :process_id

    def initialize(configuration: WorkingBro.configuration, store: WorkingBro.store)
      @configuration = configuration
      @store = store
      @process_id = "#{Socket.gethostname}:#{Process.pid}:#{SecureRandom.hex(6)}"
      @quiet = false
      @stopping = false
      @threads = []
    end

    def start
      @store.register_process(process_id)
      log(:info, "booted", concurrency: @configuration.concurrency, queues: queue_names)
      @heartbeat_thread = Thread.new { heartbeat_loop }
      @coordinator_thread = Thread.new { coordinator_loop } if @configuration.coordinator
      @threads = Array.new(@configuration.concurrency) do |index|
        Thread.new { processor_loop(index) }
      end
      @threads.each(&:join)
      self
    ensure
      finish_shutdown
    end

    def quiet
      @quiet = true
      log(:info, "quiet")
    end

    def stop(timeout: 25)
      quiet
      @stopping = true
      deadline = monotonic_now + timeout
      @threads.each do |thread|
        remaining = deadline - monotonic_now
        thread.join(remaining) if remaining.positive?
      end
      @threads.select(&:alive?).each(&:kill)
      log(:info, "stopped", timed_out_threads: @threads.count(&:alive?))
      true
    end

    private

    def processor_loop(index)
      Thread.current.name = "working-bro-processor-#{index}" if Thread.current.respond_to?(:name=)
      until @stopping
        if @quiet
          sleep @configuration.poll_interval
          next
        end

        reservation = find_work
        if reservation
          execute(reservation)
        else
          sleep @configuration.poll_interval
        end
      end
    rescue StandardError => error
      log(:error, "processor crashed", error: "#{error.class}: #{error.message}")
      retry unless @stopping
    end

    def find_work
      candidates = weighted_queues
      candidates.length.times do
        queue = candidates.sample
        reservation = @store.reserve(queue: queue, process_id: process_id)
        return reservation if reservation
        candidates.delete_at(candidates.index(queue))
      end
      nil
    end

    def execute(reservation)
      started = monotonic_now
      log(:info, "started", jid: reservation.jid, attempt_id: reservation.attempt_id, job_class: reservation.job_class)
      run_in_rails_executor do
        constantize(reservation.job_class).new.perform(*reservation.args)
      end
      @store.ack(reservation, process_id: process_id)
      log(:info, "succeeded", jid: reservation.jid, duration: monotonic_now - started)
    rescue Exception => error # rubocop:disable Lint/RescueException
      outcome = @store.fail(reservation, error, process_id: process_id)
      log(:error, "failed", jid: reservation.jid, outcome: outcome, error: "#{error.class}: #{error.message}")
    end

    def heartbeat_loop
      Thread.current.name = "working-bro-heartbeat" if Thread.current.respond_to?(:name=)
      until @stopping
        @store.heartbeat(process_id)
        sleep @configuration.heartbeat_interval
      end
    rescue StandardError => error
      log(:error, "heartbeat failed", error: "#{error.class}: #{error.message}")
      retry unless @stopping
    end

    def coordinator_loop
      Thread.current.name = "working-bro-coordinator" if Thread.current.respond_to?(:name=)
      until @stopping
        promoted = @store.promote_due
        recovered = @store.reap_dead_processes
        log(:warn, "recovered orphaned work", **recovered) if recovered[:recovered].positive? || recovered[:poisoned].positive?
        log(:debug, "promoted due work", **promoted) if promoted.values.any?(&:positive?)
        sleep @configuration.reaper_interval
      end
    rescue StandardError => error
      log(:error, "coordinator failed", error: "#{error.class}: #{error.message}")
      retry unless @stopping
    end

    def finish_shutdown
      @stopping = true
      @heartbeat_thread&.kill
      @coordinator_thread&.kill
      if @store.inflight_size(process_id).zero?
        @store.unregister_process(process_id)
      else
        log(:warn, "leaving in-flight jobs for orphan recovery", count: @store.inflight_size(process_id))
      end
    rescue StandardError => error
      log(:error, "shutdown cleanup failed", error: "#{error.class}: #{error.message}")
    end

    def queue_names
      @configuration.queues.map { |entry| entry.is_a?(Array) ? entry.first.to_s : entry.to_s }
    end

    def weighted_queues
      @configuration.queues.flat_map do |entry|
        name, weight = entry.is_a?(Array) ? entry : [entry, 1]
        Array.new(Integer(weight), name.to_s)
      end
    end

    def constantize(name)
      name.split("::").reject(&:empty?).inject(Object) { |scope, constant| scope.const_get(constant) }
    end

    def run_in_rails_executor(&block)
      if defined?(Rails.application.executor)
        Rails.application.executor.wrap(&block)
      else
        yield
      end
    end

    def log(level, message, attributes = {})
      detail = attributes.map { |key, value| "#{key}=#{value.inspect}" }.join(" ")
      WorkingBro.logger.public_send(level, ["WorkingBro", message, detail].reject(&:empty?).join(" "))
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
