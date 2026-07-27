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
        at = normalize_time(options["at"])
        expires_at = expiration_time(options["expires_in"], at)

        WorkingBro.store.enqueue(
          job_class: class_name(job_class),
          args: args,
          queue: options.fetch("queue"),
          at: at,
          max_retries: normalize_retries(options["retry"]),
          expires_at: expires_at,
          jid: options["jid"]
        )
      end

      def push_bulk(job_class, rows, options = {})
        rows.map { |args| push(job_class, args, options) }
      end

      private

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

      def normalize_time(value)
        return unless value

        value.respond_to?(:to_f) ? value.to_f : Float(value)
      end

      def expiration_time(expires_in, scheduled_at)
        return unless expires_in

        (scheduled_at || WorkingBro.store.redis_time) + Float(expires_in)
      end
    end
  end
end
