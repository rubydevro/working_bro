# frozen_string_literal: true

module WorkingBro
  class Client
    DEFAULT_OPTIONS = {
      "queue" => "default",
      "retry" => 25
    }.freeze

    class << self
      def push(job_class, args, options = {})
        options = DEFAULT_OPTIONS.merge(stringify_keys(options))
        WorkingBro.configuration.client_middleware.invoke(job_class, args, options) do |middleware_job_class, middleware_args, middleware_options|
          push_direct(middleware_job_class, middleware_args, middleware_options)
        end
      end

      def push_bulk(job_class, rows, options = {})
        rows.map { |args| push(job_class, args, options) }
      end

      private

      def push_direct(job_class, args, options)
        at = normalize_time(options["at"])
        expires_at = expiration_time(options["expires_in"], at)
        jid = options["jid"] || SecureRandom.hex(12)
        attributes = {
          jid:,
          job_class: class_name(job_class),
          args:,
          queue: options.fetch("queue"),
          at:,
          max_retries: normalize_retries(options["retry"]),
          expires_at:,
          unique: normalize_unique(options.fetch("unique", true)),
          unique_for: options["unique_for"],
          retry_for: options["retry_for"],
          backtrace: normalize_backtrace(options["backtrace"])
        }

        if Outbox.enabled?
          Outbox.enqueue(attributes)
        else
          WorkingBro.store.enqueue(**attributes)
        end
      end

      def class_name(job_class)
        job_class.respond_to?(:name) ? job_class.name : job_class.to_s
      end

      def stringify_keys(hash)
        hash.each_with_object({}) { |(key, value), result| result[key.to_s] = value }
      end

      def normalize_retries(value)
        return 0 if value == false

        Integer(value)
      end

      def normalize_unique(value)
        return :none if value == false || value.to_s == "none"
        return :until_executing if value.to_s == "until_executing"

        :until_finished
      end

      def normalize_backtrace(value)
        return 0 unless value
        return 20 if value == true

        Integer(value)
      end

      def normalize_time(value)
        return unless value

        value.respond_to?(:to_f) ? value.to_f : Float(value)
      end

      def expiration_time(expires_in, scheduled_at)
        return unless expires_in

        (scheduled_at || Time.now.to_f) + Float(expires_in)
      end
    end
  end
end
