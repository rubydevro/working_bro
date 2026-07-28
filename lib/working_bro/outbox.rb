# frozen_string_literal: true

module WorkingBro
  module Outbox
    class << self
      def enabled?(configuration = WorkingBro.configuration)
        configuration.outbox_enabled
      end

      def enqueue(attributes, configuration: WorkingBro.configuration)
        model = entry_class(configuration)
        unique_mode = attributes.fetch(:unique, :until_finished).to_s
        unique_signature = if unique_mode == "none" || unique_mode == "false"
                             nil
                           else
                             JobSignature.digest(attributes.fetch(:job_class), attributes.fetch(:args))
                           end
        if unique_signature
          active_jid = active_redis_jid(unique_signature)
          return active_jid if active_jid

          duplicate = model.find_by(unique_signature:)
          return duplicate.jid if duplicate
        end

        payload_attributes = attributes.transform_keys(&:to_s).merge("enqueued_at" => Time.now.to_f)
        existing = model.find_by(jid: attributes.fetch(:jid))
        return attributes.fetch(:jid) if existing && same_payload?(existing.payload, payload_attributes)
        raise InvalidJob, "job ID #{attributes.fetch(:jid)} already exists with a different outbox enqueue" if existing

        model.create!(
          jid: attributes.fetch(:jid),
          unique_signature:,
          payload: JSON.generate(payload_attributes),
          available_at: Time.now.utc,
          attempts: 0
        )
        attributes.fetch(:jid)
      rescue ActiveRecord::RecordNotUnique
        duplicate = unique_signature && model.find_by(unique_signature:)
        return duplicate.jid if duplicate

        retry
      rescue JSON::GeneratorError, TypeError => error
        raise InvalidJob, "outbox payload must be JSON-safe: #{error.message}"
      end

      def dispatch_batch(
        store: WorkingBro.store,
        configuration: WorkingBro.configuration,
        worker_id: "dispatcher:#{Process.pid}:#{SecureRandom.hex(6)}",
        limit: configuration.outbox_batch_size
      )
        entries = claim_batch(configuration:, worker_id:, limit:)
        entries.each_with_object({ dispatched: 0, failed: 0 }) do |entry, counts|
          if dispatch_entry(entry, store:, configuration:, worker_id:)
            counts[:dispatched] += 1
          else
            counts[:failed] += 1
          end
        end
      end

      def pending_count(configuration: WorkingBro.configuration)
        entry_class(configuration).count
      end

      def health(configuration: WorkingBro.configuration)
        model = entry_class(configuration)
        oldest = model.minimum(:created_at)
        {
          "database" => model.connection.active? ? "ok" : "error",
          "pending" => model.count,
          "oldest_age" => oldest ? Time.now.utc - oldest : 0.0
        }
      rescue StandardError => error
        { "database" => "error", "error" => "#{error.class}: #{error.message}" }
      end

      def reset_entry_class!
        remove_const(:Entry) if const_defined?(:Entry, false)
      end

      private

      def entry_class(configuration)
        return const_get(:Entry, false) if const_defined?(:Entry, false)

        require "active_record"
        table_name = configuration.outbox_table_name
        klass = Class.new(ActiveRecord::Base) do
          self.table_name = table_name
        end
        const_set(:Entry, klass)
      rescue LoadError
        raise ConfigurationError, "outbox_enabled requires Active Record"
      end

      def claim_batch(configuration:, worker_id:, limit:)
        model = entry_class(configuration)
        now = Time.now.utc
        stale_before = now - configuration.outbox_lock_timeout
        entries = []
        model.transaction(requires_new: true) do
          scope = model
            .where("available_at <= ?", now)
            .where("locked_at IS NULL OR locked_at < ?", stale_before)
            .order(:id)
            .limit(Integer(limit))
          lock = model.connection.adapter_name.match?(/sqlite/i) ? true : "FOR UPDATE SKIP LOCKED"
          entries = scope.lock(lock).to_a
          entries.each do |entry|
            entry.update_columns(locked_at: now, locked_by: worker_id, updated_at: now)
          end
        end
        entries
      end

      def dispatch_entry(entry, store:, configuration:, worker_id:)
        attributes = JSON.parse(entry.payload, symbolize_names: true)
        enqueued_at = attributes.delete(:enqueued_at)
        attributes[:at] ||= enqueued_at
        attributes[:source_enqueued_at] = enqueued_at
        store.enqueue(**attributes)
        deleted = entry.class.where(id: entry.id, locked_by: worker_id).delete_all
        deleted == 1
      rescue StandardError => error
        attempts = entry.attempts.to_i + 1
        delay = [configuration.outbox_retry_delay * (2**(attempts - 1)), 300].min
        entry.class.where(id: entry.id, locked_by: worker_id).update_all(
          attempts:,
          last_error: "#{error.class}: #{error.message}".byteslice(0, 1_000),
          available_at: Time.now.utc + delay,
          locked_at: nil,
          locked_by: nil,
          updated_at: Time.now.utc
        )
        false
      end

      def same_payload?(encoded_payload, attributes)
        existing = JSON.parse(encoded_payload)
        existing.delete("enqueued_at")
        candidate = attributes.dup
        candidate.delete("enqueued_at")
        existing == candidate
      rescue JSON::ParserError
        false
      end

      def active_redis_jid(unique_signature)
        WorkingBro.store.active_unique_jid(unique_signature)
      rescue Redis::BaseError
        nil
      end
    end
  end
end
