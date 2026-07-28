# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require "working_bro/web"

WorkingBro.configure do |config|
  config.redis_url = ENV.fetch("WB_PREVIEW_REDIS_URL", "redis://127.0.0.1:16380/15")
  config.namespace = "wb_preview"
  config.queues = %w[critical default mailers bulk]
end

store = WorkingBro.store
preview_keys = store.redis.scan_each(match: "#{store.keys.prefix}*").to_a
store.redis.unlink(*preview_keys) unless preview_keys.empty?

37.times do |index|
  store.enqueue(
    job_class: index.even? ? "GenerateReportJob" : "SendEmailJob",
    args: [{ "account_id" => 300 + index, "range" => "2026-07" }],
    queue: index < 3 ? "critical" : "default"
  )
end

store.enqueue(
  job_class: "WorkingBro::ActiveJobWrapper",
  args: [{
    "job_class" => "SendDigestJob",
    "job_id" => "preview-active-job-id",
    "provider_job_id" => nil,
    "queue_name" => "default",
    "priority" => nil,
    "arguments" => ["weekly", { "account_id" => 42 }],
    "executions" => 0
  }],
  queue: "default"
)

store.register_process("worker-01.local:4821:preview", "version" => WorkingBro::VERSION)
busy_jid = store.enqueue(job_class: "SyncInventoryJob", args: [{ "warehouse" => "EU-1" }], queue: "mailers")
store.reserve(queue: "mailers", process_id: "worker-01.local:4821:preview")

store.enqueue(
  job_class: "NightlyExportJob",
  args: [{ "format" => "csv" }],
  queue: "bulk",
  at: store.redis_time + 1_800
)

retry_jid = store.enqueue(job_class: "WebhookDeliveryJob", args: [{ "endpoint_id" => 88 }], queue: "bulk", max_retries: 5)
retry_attempt = store.reserve(queue: "bulk", process_id: "retry-preview")
store.fail(retry_attempt, RuntimeError.new("upstream request timed out"), process_id: "retry-preview")

dead_jid = store.enqueue(job_class: "BrokenImportJob", args: [{ "batch_id" => "imp_2291" }], queue: "bulk", max_retries: 0)
dead_attempt = store.reserve(queue: "bulk", process_id: "dead-preview")
store.fail(dead_attempt, ArgumentError.new("invalid import row"), process_id: "dead-preview")

success_jid = store.enqueue(job_class: "MetricsPreviewJob", args: [], queue: "critical")
success_attempt = store.reserve(queue: "critical", process_id: "metrics-preview")
store.ack(success_attempt, process_id: "metrics-preview")

current_bucket = (store.redis_time / 60).floor * 60
60.times do |index|
  bucket = current_bucket - ((59 - index) * 60)
  enqueued = 18 + (Math.sin(index / 7.0) * 9).round + (index % 4)
  success = 15 + (Math.sin((index - 3) / 7.0) * 8).round + (index % 3)
  failure = index % 11 == 0 ? 4 : index % 5 == 0 ? 2 : 0
  metric_key = store.keys.metrics_minute(bucket, "default")
  store.redis.hset(metric_key, "enqueued", enqueued, "success", success, "failure", failure)
  store.redis.expire(metric_key, WorkingBro.configuration.metrics_retention)
end

warn "Preview jobs: busy=#{busy_jid} retry=#{retry_jid} dead=#{dead_jid} success=#{success_jid}"

run WorkingBro::Web.new(actions: true, authenticator: ->(_env) { true })
