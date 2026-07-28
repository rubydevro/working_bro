# frozen_string_literal: true

module WorkingBro
  class Keys
    attr_reader :namespace

    def initialize(namespace)
      @namespace = namespace
    end

    def prefix = "#{namespace}:{#{namespace}}:"
    def queue(name) = "#{prefix}queue:#{name}"
    def queues = "#{prefix}queues"
    def job_classes = "#{prefix}job_classes"
    def ready_by_class(queue, job_class) = "#{prefix}index:ready:queue:#{queue}:class:#{job_class}"
    def busy_by_class(job_class) = "#{prefix}index:busy:class:#{job_class}"
    def scheduled_by_class(job_class) = "#{prefix}index:scheduled:class:#{job_class}"
    def retries_by_class(job_class) = "#{prefix}index:retries:class:#{job_class}"
    def dead_by_class(job_class) = "#{prefix}index:dead:class:#{job_class}"
    def inflight(process_id) = "#{prefix}inflight:#{process_id}"
    def job(job_id) = "#{prefix}job:#{job_id}"
    def unique_job(signature) = "#{prefix}unique:#{signature}"
    def job_crashes(job_id) = "#{prefix}job_crashes:#{job_id}"
    def job_attempts(job_id) = "#{prefix}job_attempts:#{job_id}"
    def attempt(attempt_id) = "#{prefix}attempt:#{attempt_id}"
    def scheduled = "#{prefix}scheduled"
    def retries = "#{prefix}retries"
    def dead = "#{prefix}dead"
    def processes = "#{prefix}processes"
    def process(process_id) = "#{prefix}process:#{process_id}"
    def coordinator_lock = "#{prefix}coordinator:lock"
    def coordinator_epoch = "#{prefix}coordinator:epoch"
    def paused = "#{prefix}paused"
    def events = "#{prefix}events"
    def metrics_minute(bucket, queue) = "#{prefix}metrics:minute:#{Integer(bucket)}:queue:#{queue}"
  end
end
