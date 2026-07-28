# frozen_string_literal: true

module WorkingBro
  class MiddlewareChain
    def initialize
      @entries = []
      @mutex = Mutex.new
    end

    def add(middleware, *arguments)
      @mutex.synchronize { @entries << [middleware, arguments] }
      self
    end

    def prepend(middleware, *arguments)
      @mutex.synchronize { @entries.unshift([middleware, arguments]) }
      self
    end

    def clear
      @mutex.synchronize { @entries.clear }
      self
    end

    def invoke(*arguments, &final)
      entries = @mutex.synchronize { @entries.dup }
      traverse = lambda do |index, current_arguments|
        return final.call(*current_arguments) if index >= entries.length

        middleware, constructor_arguments = entries.fetch(index)
        instance = middleware.respond_to?(:call) && !middleware.is_a?(Class) ?
          middleware : middleware.new(*constructor_arguments)
        instance.call(*current_arguments) do |*next_arguments|
          traverse.call(index + 1, next_arguments.empty? ? current_arguments : next_arguments)
        end
      end
      traverse.call(0, arguments)
    end
  end

  class LifecycleCallbacks
    EVENTS = %i[startup shutdown error death recovery].freeze

    def initialize
      @callbacks = EVENTS.to_h { |event| [event, []] }
      @mutex = Mutex.new
    end

    def add(event, &block)
      event = event.to_sym
      raise ArgumentError, "unknown lifecycle event #{event.inspect}" unless EVENTS.include?(event)
      raise ArgumentError, "callback block is required" unless block

      @mutex.synchronize { @callbacks.fetch(event) << block }
      self
    end

    def fire(event, payload)
      callbacks = @mutex.synchronize { @callbacks.fetch(event.to_sym).dup }
      callbacks.filter_map do |callback|
        callback.call(payload)
        nil
      rescue StandardError => error
        error
      end
    end

    def clear
      @mutex.synchronize { @callbacks.each_value(&:clear) }
      self
    end
  end
end
