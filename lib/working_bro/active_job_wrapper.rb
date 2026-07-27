# frozen_string_literal: true

module WorkingBro
  # This class must be available in every worker process, even when the
  # Active Job adapter itself was loaded only in the enqueueing Rails process.
  class ActiveJobWrapper
    include Job

    def perform(serialized_job)
      unless defined?(ActiveJob::Base)
        raise ConfigurationError, "Active Job is not loaded; boot the Rails environment with -r ./config/environment"
      end

      ActiveJob::Base.execute(serialized_job)
    end
  end
end
