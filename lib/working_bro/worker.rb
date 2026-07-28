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
      @store.register_process(process_id, process_metadata("running"))
      log(:info, "booted", concurrency: @configuration.concurrency, queues: queue_names)
      fire_callback(:startup, worker: self, process_id:)
      @heartbeat_thread = Thread.new { heartbeat_loop }
      @coordinator_thread = Thread.new { coordinator_loop } if @configuration.coordinator
      @outbox_thread = Thread.new { outbox_loop } if Outbox.enabled?(@configuration)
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
      @store.update_process(process_id, "status" => "quiet", "quiet_at" => @store.redis_time)
      log(:info, "quiet")
    end

    def stop(timeout: nil)
      quiet
      @stopping = true
      @store.update_process(process_id, "status" => "stopping", "stopping_at" => @store.redis_time)
      timeout = @configuration.shutdown_timeout if timeout.nil?
      deadline = monotonic_now + timeout
      @threads.each do |thread|
        remaining = deadline - monotonic_now
        thread.join(remaining) if remaining.positive?
      end
      timed_out = @threads.count(&:alive?)
      @threads.select(&:alive?).each(&:kill)
      log(:info, "stopped", timed_out_threads: timed_out)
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
      Thread.current[:working_bro_job_context] = { store: @store, jid: reservation.jid }
      raise JobCancelled, "job cancellation requested" if @store.cancel_requested?(reservation.jid)

      run_in_rails_executor do
        @configuration.server_middleware.invoke(reservation) do |current_reservation|
          constantize(current_reservation.job_class).new.perform(*current_reservation.args)
        end
      end
      @store.ack(reservation, process_id: process_id)
      log(:info, "succeeded", jid: reservation.jid, duration: monotonic_now - started)
    rescue JobCancelled
      @store.ack_cancelled(reservation, process_id: process_id)
      log(:info, "cancelled", jid: reservation.jid, duration: monotonic_now - started)
    rescue Exception => error # rubocop:disable Lint/RescueException
      job_class = constantize(reservation.job_class)
      retryable = !job_class.respond_to?(:discard_on) ||
        job_class.discard_on.none? { |exception| error.is_a?(exception) }
      retry_count = Integer(@store.job(reservation.jid).fetch("retry_count", 0))
      delay = if job_class.respond_to?(:retry_delay) && job_class.retry_delay
                job_class.retry_delay.call(retry_count + 1, error)
              end
      outcome = @store.fail(
        reservation, error, process_id: process_id,
        retry_delay: delay, retryable:
      )
      payload = { worker: self, reservation:, error:, outcome: }
      fire_callback(:error, **payload)
      if outcome == :dead
        begin
          job_class.retries_exhausted&.call(reservation, error) if job_class.respond_to?(:retries_exhausted)
        rescue StandardError => hook_error
          log(:error, "retries exhausted hook failed", jid: reservation.jid, error: "#{hook_error.class}: #{hook_error.message}")
        end
        fire_callback(:death, **payload)
      end
      log(:error, "failed", jid: reservation.jid, outcome: outcome, error: "#{error.class}: #{error.message}")
    ensure
      Thread.current[:working_bro_job_context] = nil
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
        @coordinator_lease = @store.acquire_coordinator(process_id, lease: @coordinator_lease)
        if @coordinator_lease
          begin
            promoted = @store.promote_due(coordinator_lease: @coordinator_lease)
            recovered = @store.reap_dead_processes(coordinator_lease: @coordinator_lease)
            fire_callback(:recovery, worker: self, **recovered) if recovered[:recovered].positive? || recovered[:poisoned].positive?
            log(:warn, "recovered orphaned work", **recovered) if recovered[:recovered].positive? || recovered[:poisoned].positive?
            log(:debug, "promoted due work", **promoted) if promoted.values.any?(&:positive?)
          rescue StaleCoordinatorLease
            @coordinator_lease = nil
          end
        end
        sleep @configuration.reaper_interval
      end
    rescue StandardError => error
      log(:error, "coordinator failed", error: "#{error.class}: #{error.message}")
      retry unless @stopping
    end

    def outbox_loop
      Thread.current.name = "working-bro-outbox" if Thread.current.respond_to?(:name=)
      until @stopping
        result = Outbox.dispatch_batch(
          store: @store,
          configuration: @configuration,
          worker_id: "outbox:#{process_id}"
        )
        log(:debug, "dispatched outbox", **result) if result.values.any?(&:positive?)
        sleep @configuration.outbox_poll_interval
      end
    rescue StandardError => error
      log(:error, "outbox failed", error: "#{error.class}: #{error.message}")
      retry unless @stopping
    end

    def finish_shutdown
      @stopping = true
      @heartbeat_thread&.kill
      @coordinator_thread&.kill
      @outbox_thread&.kill
      @store.release_coordinator(@coordinator_lease) if @coordinator_lease
      fire_callback(:shutdown, worker: self, process_id:)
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

    def process_metadata(status)
      {
        "version" => WorkingBro::VERSION,
        "status" => status,
        "queues" => JSON.generate(queue_names),
        "release_id" => @configuration.release_id.to_s,
        "environment" => @configuration.environment.to_s
      }.merge(@configuration.process_metadata.transform_keys(&:to_s))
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

    def fire_callback(event, **payload)
      @configuration.callbacks.fire(event, payload).each do |error|
        log(:error, "callback failed", event:, error: "#{error.class}: #{error.message}")
      end
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
