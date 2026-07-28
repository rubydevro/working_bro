# frozen_string_literal: true

require "socket"
require_relative "scripts"

module WorkingBro
  Reservation = Data.define(:jid, :job_class, :args, :attempt_id, :token, :queue, :max_retries, :expires_at)
  CoordinatorLease = Data.define(:process_id, :token)

  class Store
    attr_reader :redis, :keys, :configuration

    def initialize(configuration, redis: nil)
      @configuration = configuration
      @keys = Keys.new(configuration.namespace)
      @redis = redis || Redis.new(url: configuration.redis_url)
    end

    def close
      redis.close
    rescue Redis::BaseError
      nil
    end

    def enqueue(job_class:, args:, queue:, at: nil, max_retries: 25, expires_at: nil,
      jid: nil, unique: :until_finished, unique_for: nil, retry_for: nil,
      backtrace: 0, source_enqueued_at: nil)
      jid ||= SecureRandom.hex(12)
      now = redis_time
      scheduled_at = at ? Float(at) : now
      expires = expires_at ? Float(expires_at) : 0
      validate_json_value!(args)
      encoded_args = JSON.generate(args)
      JSON.parse(encoded_args)
      display_class = display_job_class(job_class, args)
      unique_mode = normalize_unique_mode(unique)
      unique_signature = unique_mode == "none" ? "" : JobSignature.digest(job_class, args)
      unique_ttl = unique_for ? Float(unique_for).ceil : 0
      retry_deadline = retry_for ? now + Float(retry_for) : 0
      raise InvalidJob, "unique_for must be positive" if unique_for && unique_ttl <= 0
      raise InvalidJob, "retry_for must be positive" if retry_for && Float(retry_for) <= 0
      raise InvalidJob, "backtrace must be non-negative" if Integer(backtrace).negative?
      fingerprint = enqueue_fingerprint(
        job_class: job_class.to_s,
        args:,
        queue: queue.to_s,
        at: at ? scheduled_at : nil,
        max_retries: Integer(max_retries),
        expires_at: expires_at ? expires : nil,
        unique: unique_mode,
        unique_for: unique_ttl,
        retry_for: retry_for,
        backtrace: Integer(backtrace)
      )

      created = redis.eval(
        Scripts::ENQUEUE,
        keys: [
          keys.job(jid), keys.queue(queue), keys.queues, keys.scheduled, keys.events,
          keys.metrics_minute(minute_bucket(now), queue), keys.job_classes,
          keys.unique_job(unique_signature.empty? ? "disabled:#{jid}" : unique_signature)
        ],
        argv: [
          jid, job_class.to_s, encoded_args, queue.to_s, now, scheduled_at,
          Integer(max_retries), expires, configuration.metrics_retention,
          display_class, keys.prefix, fingerprint, unique_signature,
          unique_mode, unique_ttl, retry_deadline, Integer(backtrace),
          source_enqueued_at ? [now - Float(source_enqueued_at), 0].max : 0
        ]
      )
      status, accepted_jid = created
      raise InvalidJob, "job ID #{jid} already exists with a different enqueue" if Integer(status).zero?

      accepted_jid
    rescue JSON::GeneratorError, TypeError => error
      raise InvalidJob, "arguments must be JSON-safe: #{error.message}"
    end

    def reserve(queue:, process_id:)
      now = redis_time
      attempt_id = SecureRandom.hex(12)
      token = SecureRandom.hex(16)
      row = redis.eval(
        Scripts::RESERVE,
        keys: [keys.queue(queue), keys.inflight(process_id), keys.paused, keys.events],
        argv: [queue.to_s, process_id, attempt_id, token, now, keys.prefix]
      )
      return unless row

      Reservation.new(
        jid: row[0],
        job_class: row[1],
        args: JSON.parse(row[2]),
        attempt_id: row[3],
        token: row[4],
        queue: queue.to_s,
        max_retries: Integer(row[5]),
        expires_at: Float(row[6])
      )
    rescue JSON::ParserError => error
      raise InvalidJob, "stored payload is invalid JSON: #{error.message}"
    end

    def ack(reservation, process_id:)
      now = redis_time
      result = redis.eval(
        Scripts::ACK,
        keys: [
          keys.inflight(process_id), keys.events,
          keys.metrics_minute(minute_bucket(now), reservation.queue)
        ],
        argv: [
          reservation.jid, reservation.attempt_id, reservation.token, now,
          keys.prefix, configuration.history_retention
        ]
      )
      raise StaleReservation, "attempt #{reservation.attempt_id} no longer owns job #{reservation.jid}" unless result == 1

      true
    end

    def ack_cancelled(reservation, process_id:)
      now = redis_time
      result = redis.eval(
        Scripts::ACK_CANCELLED,
        keys: [keys.inflight(process_id), keys.events],
        argv: [
          reservation.jid, reservation.attempt_id, reservation.token, now,
          keys.prefix, configuration.history_retention
        ]
      )
      raise StaleReservation, "attempt #{reservation.attempt_id} no longer owns job #{reservation.jid}" unless result == 1

      true
    end

    def fail(reservation, error, process_id:, retry_delay: nil, retryable: true)
      now = redis_time
      retry_count = Integer(redis.hget(keys.job(reservation.jid), "retry_count") || 0)
      delay = [retry_delay.nil? ? default_retry_delay(retry_count) : Float(retry_delay), 0].max
      retry_at = now + delay
      backtrace_lines = Integer(redis.hget(keys.job(reservation.jid), "backtrace_lines") || 0)
      encoded_backtrace = JSON.generate(Array(error.backtrace).first(backtrace_lines))
      result = redis.eval(
        Scripts::FAIL,
        keys: [
          keys.inflight(process_id), keys.retries, keys.dead, keys.events,
          keys.metrics_minute(minute_bucket(now), reservation.queue)
        ],
        argv: [
          reservation.jid, reservation.attempt_id, reservation.token, now,
          error.class.name, error.message.to_s.byteslice(0, 1_000), retry_at, reservation.queue,
          keys.prefix, configuration.history_retention, retryable ? "1" : "0",
          encoded_backtrace, delay
        ]
      )
      raise StaleReservation, "attempt #{reservation.attempt_id} no longer owns job #{reservation.jid}" if result.first == "stale"

      result.first.to_sym
    end

    def register_process(process_id, metadata = {})
      now = redis_time
      values = {
        "process_id" => process_id,
        "hostname" => Socket.gethostname,
        "pid" => Process.pid,
        "started_at" => now,
        "concurrency" => configuration.concurrency
      }.merge(metadata.transform_keys(&:to_s))
      redis.multi do |transaction|
        transaction.hset(keys.process(process_id), values)
        transaction.zadd(keys.processes, now, process_id)
      end
      true
    end

    def heartbeat(process_id)
      now = redis_time
      redis.multi do |transaction|
        transaction.hset(keys.process(process_id), "heartbeat_at", now)
        transaction.zadd(keys.processes, now, process_id)
      end
      now
    end

    def update_process(process_id, metadata)
      redis.hset(keys.process(process_id), metadata.transform_keys(&:to_s))
    end

    def unregister_process(process_id)
      redis.multi do |transaction|
        transaction.zrem(keys.processes, process_id)
        transaction.del(keys.process(process_id))
      end
    end

    def acquire_coordinator(process_id, lease: nil, ttl: configuration.coordinator_lease_ttl)
      candidate = "#{process_id}:#{SecureRandom.hex(12)}"
      token = redis.eval(
        Scripts::ACQUIRE_COORDINATOR,
        keys: [keys.coordinator_lock, keys.coordinator_epoch],
        argv: [lease&.token.to_s, candidate, (Float(ttl) * 1_000).ceil]
      )
      token ? CoordinatorLease.new(process_id:, token:) : nil
    end

    def release_coordinator(lease)
      redis.eval(
        Scripts::RELEASE_COORDINATOR,
        keys: [keys.coordinator_lock],
        argv: [lease.token]
      ) == 1
    end

    def reap_dead_processes(limit: 100, coordinator_lease: nil)
      cutoff = redis_time - configuration.dead_after
      process_ids = redis.zrangebyscore(keys.processes, "-inf", cutoff, limit: [0, limit])
      process_ids.each_with_object({ recovered: 0, poisoned: 0, processes: 0 }) do |process_id, totals|
        result = redis.eval(
          Scripts::RECOVER,
          keys: [keys.processes, keys.inflight(process_id), keys.dead, keys.events, keys.coordinator_lock],
          argv: [
            process_id, cutoff, 1_000, keys.prefix, redis_time,
            configuration.max_crashes, coordinator_lease&.token.to_s,
            Float(configuration.crash_window).ceil
          ]
        )
        raise StaleCoordinatorLease, "coordinator lease was lost" if Integer(result[0]).negative?

        totals[:recovered] += Integer(result[0])
        totals[:poisoned] += Integer(result[1])
        totals[:processes] += 1
      end
    end

    def promote_due(limit: 1_000, coordinator_lease: nil)
      now = redis_time
      scheduled = promote_set(keys.scheduled, now, limit, coordinator_lease)
      retries = promote_set(keys.retries, now, limit, coordinator_lease)
      { scheduled: scheduled, retries: retries }
    end

    def pause(queue)
      redis.sadd(keys.paused, queue.to_s)
    end

    def unpause(queue)
      redis.srem(keys.paused, queue.to_s)
    end

    def paused?(queue)
      redis.sismember(keys.paused, queue.to_s)
    end

    def active_unique_jid(signature)
      jid = redis.get(keys.unique_job(signature))
      return unless jid

      state = redis.hget(keys.job(jid), "state")
      return jid if %w[ready scheduled reserved retry_wait].include?(state)

      nil
    end

    def cancel(jid)
      redis.eval(
        Scripts::CANCEL,
        keys: [keys.job(jid), keys.scheduled, keys.retries, keys.events],
        argv: [jid, redis_time, keys.prefix]
      ).to_sym
    end

    def cancel_requested?(jid)
      !redis.hget(keys.job(jid), "cancel_requested_at").nil?
    end

    def retry_dead(jid)
      redis.eval(
        Scripts::RETRY_DEAD,
        keys: [keys.job(jid), keys.dead, keys.events],
        argv: [jid, redis_time, keys.prefix]
      ).to_sym
    end

    def delete_job(jid)
      redis.eval(
        Scripts::DELETE_JOB,
        keys: [keys.job(jid), keys.scheduled, keys.retries, keys.dead, keys.events],
        argv: [jid, redis_time, keys.prefix]
      ).to_sym
    end

    def job(jid)
      values = redis.hgetall(keys.job(jid))
      return if values.empty?

      values.merge("args" => JSON.parse(values.fetch("args")))
    end

    def queue_size(queue, job_class: nil)
      return redis.zcard(keys.ready_by_class(queue, job_class)) if job_class

      redis.llen(keys.queue(queue))
    end

    def inflight_size(process_id)
      redis.llen(keys.inflight(process_id))
    end

    def queue_names
      redis.smembers(keys.queues).sort
    end

    def job_classes
      redis.zrange(keys.job_classes, 0, -1).sort
    end

    def queued_jobs(queue, offset: 0, limit: 100, job_class: nil)
      ids = if job_class
              redis.zrevrange(keys.ready_by_class(queue, job_class), offset, offset + limit - 1)
            else
              redis.lrange(keys.queue(queue), offset, offset + limit - 1)
            end
      jobs_for(ids)
    end

    def scheduled_size(job_class: nil)
      redis.zcard(job_class ? keys.scheduled_by_class(job_class) : keys.scheduled)
    end

    def scheduled_jobs(offset: 0, limit: 100, job_class: nil)
      jobs_from_sorted_set(job_class ? keys.scheduled_by_class(job_class) : keys.scheduled, offset:, limit:)
    end

    def retry_size(job_class: nil)
      redis.zcard(job_class ? keys.retries_by_class(job_class) : keys.retries)
    end

    def retry_jobs(offset: 0, limit: 100, job_class: nil)
      jobs_from_sorted_set(job_class ? keys.retries_by_class(job_class) : keys.retries, offset:, limit:)
    end

    def dead_size(job_class: nil)
      redis.zcard(job_class ? keys.dead_by_class(job_class) : keys.dead)
    end

    def dead_jobs(offset: 0, limit: 100, job_class: nil)
      jobs_from_sorted_set(job_class ? keys.dead_by_class(job_class) : keys.dead, offset:, limit:)
    end

    def processes
      redis.zrange(keys.processes, 0, -1, with_scores: true).map do |process_id, heartbeat_at|
        redis.hgetall(keys.process(process_id)).merge(
          "process_id" => process_id,
          "heartbeat_at" => heartbeat_at.to_s,
          "inflight_count" => inflight_size(process_id).to_s
        )
      end
    end

    def busy_size(job_class: nil)
      return redis.zcard(keys.busy_by_class(job_class)) if job_class

      processes.sum { |process| process.fetch("inflight_count").to_i }
    end

    def busy_jobs(job_class: nil, offset: 0, limit: nil)
      if job_class
        last = limit ? offset + limit - 1 : -1
        return jobs_for(redis.zrevrange(keys.busy_by_class(job_class), offset, last)).map do |entry|
          entry.merge("worker_process_id" => entry["process_id"])
        end
      end

      jobs = processes.flat_map do |process|
        process_id = process.fetch("process_id")
        jobs_for(redis.lrange(keys.inflight(process_id), 0, -1)).map do |entry|
          entry.merge("worker_process_id" => process_id)
        end
      end
      limit ? (jobs.slice(offset, limit) || []) : jobs.drop(offset)
    end

    def recent_events(limit: 100)
      redis.xrevrange(keys.events, "+", "-", count: limit).map do |event_id, fields|
        fields.merge("event_id" => event_id)
      end
    end

    def attempts_for(jid)
      redis.lrange(keys.job_attempts(jid), 0, -1).reverse.filter_map do |attempt_id|
        values = redis.hgetall(keys.attempt(attempt_id))
        values.empty? ? nil : values
      end
    end

    def events_for(jid, scan_limit: 1_000)
      recent_events(limit: scan_limit).select { |event| event["jid"] == jid }
    end

    def minute_metrics(minutes: 60, through: nil, queues: nil, include_empty: false)
      raise ArgumentError, "minutes must be positive" unless minutes.positive?

      final_bucket = minute_bucket(through || redis_time)
      first_bucket = final_bucket - ((minutes - 1) * 60)
      queues = Array(queues || queue_names).map(&:to_s)
      (first_bucket..final_bucket).step(60).flat_map do |bucket|
        queues.filter_map do |queue|
          values = redis.hgetall(keys.metrics_minute(bucket, queue))
          counts = {
            "enqueued" => Integer(values.fetch("enqueued", 0)),
            "success" => Integer(values.fetch("success", 0)),
            "failure" => Integer(values.fetch("failure", 0)),
            "execution_seconds" => Float(values.fetch("execution_seconds", 0)),
            "queue_latency_seconds" => Float(values.fetch("queue_latency_seconds", 0))
          }
          next if !include_empty && counts.values.all?(&:zero?)

          counts.merge("bucket" => bucket, "queue" => queue)
        end
      end
    end

    def redis_time
      seconds, microseconds = redis.time
      seconds.to_f + (microseconds.to_f / 1_000_000)
    end

    def health
      now = redis_time
      {
        "redis" => redis.ping == "PONG" ? "ok" : "error",
        "processes" => redis.zcard(keys.processes),
        "stale_processes" => redis.zcount(keys.processes, "-inf", now - configuration.dead_after),
        "coordinator" => redis.get(keys.coordinator_lock),
        "queues" => queue_names.to_h { |queue| [queue, queue_size(queue)] },
        "retries" => retry_size,
        "dead" => dead_size
      }
    end

    def check_invariants(limit: 1_000)
      issues = []
      redis.scan_each(match: "#{keys.prefix}job:*", count: 100).take(limit).each do |job_key|
        values = redis.hgetall(job_key)
        jid = values["jid"]
        next unless jid

        state = values["state"]
        queue = values["queue"]
        present = case state
                  when "ready" then !redis.lpos(keys.queue(queue), jid).nil?
                  when "scheduled" then !redis.zscore(keys.scheduled, jid).nil?
                  when "retry_wait" then !redis.zscore(keys.retries, jid).nil?
                  when "dead" then !redis.zscore(keys.dead, jid).nil?
                  when "reserved"
                    process_id = values["process_id"]
                    process_id && !redis.lpos(keys.inflight(process_id), jid).nil?
                  else true
                  end
        issues << { "type" => "job_missing_from_state_index", "jid" => jid, "state" => state } unless present

        signature = values["unique_signature"]
        mode = values["unique_mode"]
        should_lock = !signature.to_s.empty? &&
          %w[ready scheduled retry_wait].include?(state) ||
          (!signature.to_s.empty? && mode == "until_finished" && state == "reserved")
        lock_jid = signature.to_s.empty? ? nil : redis.get(keys.unique_job(signature))
        if should_lock && lock_jid != jid
          issues << { "type" => "missing_uniqueness_lock", "jid" => jid, "state" => state }
        elsif !should_lock && lock_jid == jid
          issues << { "type" => "stale_uniqueness_lock", "jid" => jid, "state" => state }
        end
      end

      queue_names.each do |queue|
        redis.lrange(keys.queue(queue), 0, limit - 1).each do |jid|
          state = redis.hget(keys.job(jid), "state")
          issues << { "type" => "dangling_queue_entry", "jid" => jid, "queue" => queue } unless state == "ready"
        end
      end
      redis.scan_each(match: "#{keys.prefix}unique:*", count: 100).take(limit).each do |unique_key|
        jid = redis.get(unique_key)
        state = jid && redis.hget(keys.job(jid), "state")
        unless %w[ready scheduled reserved retry_wait].include?(state)
          issues << { "type" => "dangling_uniqueness_lock", "jid" => jid, "key" => unique_key }
        end
      end
      issues
    end

    private

    def normalize_unique_mode(value)
      return "none" if value == false || value.to_s == "none"
      return "until_executing" if value.to_s == "until_executing"
      return "until_finished" if value == true || value.to_s == "until_finished"

      raise InvalidJob, "unique must be false, :until_executing, or :until_finished"
    end

    def enqueue_fingerprint(job_class:, args:, queue:, at:, max_retries:, expires_at:, **options)
      Digest::SHA256.hexdigest(JSON.generate(
        "class" => job_class,
        "args" => args,
        "queue" => queue,
        "at" => at,
        "max_retries" => max_retries,
        "expires_at" => expires_at,
        "options" => options
      ))
    end

    def display_job_class(job_class, args)
      return job_class.to_s unless job_class.to_s == "WorkingBro::ActiveJobWrapper"

      payload = args.first
      payload.is_a?(Hash) ? payload.fetch("job_class", job_class).to_s : job_class.to_s
    end

    def promote_set(set_key, now, limit, coordinator_lease)
      result = redis.eval(
        Scripts::PROMOTE,
        keys: [set_key, keys.events, keys.coordinator_lock],
        argv: [now, limit, keys.prefix, coordinator_lease&.token.to_s]
      )
      raise StaleCoordinatorLease, "coordinator lease was lost" if Integer(result).negative?

      result
    end

    def default_retry_delay(retry_count)
      (retry_count**4) + 15 + (rand(10) * (retry_count + 1))
    end

    def minute_bucket(time)
      (Float(time) / 60).floor * 60
    end

    def jobs_for(ids)
      ids.filter_map do |jid|
        values = redis.hgetall(keys.job(jid))
        values.empty? ? nil : values
      end
    end

    def jobs_from_sorted_set(set_key, offset:, limit:)
      redis.zrange(set_key, offset, offset + limit - 1, with_scores: true).filter_map do |jid, score|
        values = redis.hgetall(keys.job(jid))
        values.empty? ? nil : values.merge("set_score" => score.to_s)
      end
    end

    def validate_json_value!(value, path = "$")
      case value
      when nil, true, false, String, Integer
        nil
      when Float
        raise InvalidJob, "#{path} must be a finite number" unless value.finite?
      when Array
        value.each_with_index { |item, index| validate_json_value!(item, "#{path}[#{index}]") }
      when Hash
        value.each do |key, item|
          raise InvalidJob, "#{path} contains a non-string key" unless key.is_a?(String)

          validate_json_value!(item, "#{path}.#{key}")
        end
      else
        raise InvalidJob, "#{path} contains unsupported #{value.class}"
      end
    end
  end
end
