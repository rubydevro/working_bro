# frozen_string_literal: true

module WorkingBro
  module Job
    def self.included(base)
      base.extend(ClassMethods)
      base.instance_variable_set(:@working_bro_options, {})
    end

    module ClassMethods
      def working_bro_options(options = nil)
        if options
          @working_bro_options = inherited_working_bro_options.merge(options.transform_keys(&:to_s))
        else
          inherited_working_bro_options.merge(@working_bro_options || {})
        end
      end

      alias job_options working_bro_options

      def retry_delay(&block)
        return @working_bro_retry_delay = block if block

        @working_bro_retry_delay
      end

      def retries_exhausted(&block)
        return @working_bro_retries_exhausted = block if block

        @working_bro_retries_exhausted
      end

      def discard_on(*exceptions)
        @working_bro_discard_exceptions ||= []
        @working_bro_discard_exceptions.concat(exceptions) unless exceptions.empty?
        @working_bro_discard_exceptions
      end

      def perform_async(*args)
        Client.push(self, args, working_bro_options)
      end

      def perform_in(interval, *args)
        set("at" => Time.now.to_f + Float(interval)).perform_async(*args)
      end

      def perform_at(time, *args)
        set("at" => time.to_f).perform_async(*args)
      end

      def perform_bulk(rows)
        Client.push_bulk(self, rows, working_bro_options)
      end

      def set(options = {})
        Setter.new(self, working_bro_options.merge(options.transform_keys(&:to_s)))
      end

      private

      def inherited_working_bro_options
        superclass.respond_to?(:working_bro_options) ? superclass.working_bro_options : {}
      end
    end

    class Setter
      def initialize(job_class, options)
        @job_class = job_class
        @options = options
      end

      def perform_async(*args)
        Client.push(@job_class, args, @options)
      end

      def perform_in(interval, *args)
        Client.push(@job_class, args, @options.merge("at" => Time.now.to_f + Float(interval)))
      end

      def perform_at(time, *args)
        Client.push(@job_class, args, @options.merge("at" => time.to_f))
      end
    end
  end
end
