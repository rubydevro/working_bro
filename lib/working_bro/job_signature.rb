# frozen_string_literal: true

module WorkingBro
  module JobSignature
    module_function

    def digest(job_class, args)
      display_class, application_args = application_identity(job_class, args)
      Digest::SHA256.hexdigest(JSON.generate([
        display_class,
        canonicalize(application_args)
      ]))
    end

    def application_identity(job_class, args)
      return [job_class.to_s, args] unless job_class.to_s == "WorkingBro::ActiveJobWrapper"

      payload = args.first
      return [job_class.to_s, args] unless payload.is_a?(Hash)

      [
        payload.fetch("job_class", job_class).to_s,
        payload.fetch("arguments", [])
      ]
    end

    def canonicalize(value)
      case value
      when Array
        value.map { |item| canonicalize(item) }
      when Hash
        value.keys.sort_by(&:to_s).each_with_object({}) do |key, result|
          result[key] = canonicalize(value.fetch(key))
        end
      else
        value
      end
    end
    private_class_method :canonicalize
  end
end
