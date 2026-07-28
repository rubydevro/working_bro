# frozen_string_literal: true

require "working_bro"

module ActiveJob
  module QueueAdapters
    class WorkingBroAdapter
      def enqueue(job)
        enqueue_at(job, nil)
      end

      def enqueue_at(job, timestamp)
        options = { queue: job.queue_name }
        options[:at] = timestamp if timestamp
        options[:jid] = job.job_id
        job.provider_job_id = WorkingBro::Client.push(
          WorkingBro::ActiveJobWrapper,
          [job.serialize],
          options
        )
      end

      def enqueue_all(jobs)
        jobs.count do |job|
          enqueue(job)
          true
        end
      end
    end
  end
end
