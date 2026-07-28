# frozen_string_literal: true

require_relative "test_helper"
require "rack/mock"
require "working_bro/web"

class WebTest < WorkingBroTestCase
  def setup
    super
    @request = Rack::MockRequest.new(WorkingBro::Web.new(store: @store))
  end

  def test_overview_and_queue_pages
    jid = @store.enqueue(job_class: "EmailJob", args: ["hello"], queue: "default")

    overview = @request.get("/")
    queues = @request.get("/queues")
    queue = @request.get("/queues/default")

    assert_equal 200, overview.status
    assert_includes overview.body, "WorkingBro"
    assert_includes overview.body, 'class="topbar"'
    assert_includes overview.body, 'class="nav-box active"'
    assert_includes overview.body, 'class="stat-card default"'
    assert_includes overview.body, "Ready"
    assert_includes queues.body, "default"
    assert_includes queue.body, jid
    assert_includes queue.body, "EmailJob"
  end

  def test_health_endpoints_are_json_and_readiness_checks_invariants
    live = @request.get("/health/live")
    ready = @request.get("/health/ready")

    assert_equal 200, live.status
    assert_equal "ok", JSON.parse(live.body).fetch("status")
    assert_equal 200, ready.status
    assert_equal "ok", JSON.parse(ready.body).fetch("redis")

    jid = @store.enqueue(job_class: "BrokenHealthJob", args: [], queue: "default")
    @store.redis.lrem(@store.keys.queue("default"), 1, jid)
    unhealthy = @request.get("/health")
    assert_equal 503, unhealthy.status
    assert_operator JSON.parse(unhealthy.body).fetch("invariants"), :>, 0
  end

  def test_busy_process_and_job_detail_pages
    @store.register_process("process-1")
    jid = @store.enqueue(job_class: "SlowJob", args: ["<script>alert(1)</script>"], queue: "default")
    @store.reserve(queue: "default", process_id: "process-1")

    busy = @request.get("/busy")
    processes = @request.get("/processes")
    detail = @request.get("/jobs/#{jid}")

    assert_includes busy.body, jid
    assert_includes processes.body, "process-1"
    assert_includes detail.body, "SlowJob"
    assert_includes detail.body, "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute_includes detail.body, "<script>alert(1)</script>"
  end

  def test_scheduled_retry_dead_and_event_pages
    scheduled_jid = @store.enqueue(
      job_class: "LaterJob",
      args: [],
      queue: "default",
      at: @store.redis_time + 600
    )

    retry_jid = @store.enqueue(job_class: "RetryJob", args: [], queue: "default", max_retries: 1)
    retry_reservation = @store.reserve(queue: "default", process_id: "process-retry")
    @store.fail(retry_reservation, RuntimeError.new("try again"), process_id: "process-retry")

    dead_jid = @store.enqueue(job_class: "DeadJob", args: [], queue: "dead_queue", max_retries: 0)
    dead_reservation = @store.reserve(queue: "dead_queue", process_id: "process-dead")
    @store.fail(dead_reservation, RuntimeError.new("stays broken"), process_id: "process-dead")

    assert_includes @request.get("/scheduled").body, scheduled_jid
    assert_includes @request.get("/retries").body, retry_jid
    assert_includes @request.get("/dead").body, dead_jid
    assert_includes @request.get("/events").body, "retry_wait"
    assert_includes @request.get("/events").body, "dead"
  end

  def test_links_honor_the_mount_prefix
    @store.enqueue(job_class: "MountedJob", args: [], queue: "default")

    response = @request.get("/queues", "SCRIPT_NAME" => "/working_bro")

    assert_includes response.body, 'href="/working_bro/queues/default"'
  end

  def test_metrics_page_shows_per_queue_counters
    @store.enqueue(job_class: "MetricJob", args: [], queue: "metrics_queue")
    reservation = @store.reserve(queue: "metrics_queue", process_id: "metrics-worker")
    @store.ack(reservation, process_id: "metrics-worker")

    response = @request.get("/metrics")

    assert_equal 200, response.status
    assert_includes response.body, "metrics_queue"
    assert_includes response.body, 'class="metrics-chart"'
    assert_includes response.body, "data-working-bro-metrics"
    assert_includes response.body, 'src="/assets/chart.umd.min.js"'
    assert_includes response.body, 'src="/assets/metrics.js"'
    refute_includes response.body, '<svg class="metrics-chart"'
    assert_includes response.body, "Throughput"
    assert_includes response.body, "Succeeded"
    assert_includes response.body, "Failed attempts"
  end

  def test_metrics_json_exposes_aligned_live_chart_series
    @store.enqueue(job_class: "MetricJob", args: [], queue: "metrics_queue")
    reservation = @store.reserve(queue: "metrics_queue", process_id: "metrics-worker")
    @store.ack(reservation, process_id: "metrics-worker")

    response = @request.get("/metrics.json?minutes=2")
    payload = JSON.parse(response.body)

    assert_equal 200, response.status
    assert_equal "application/json; charset=utf-8", response.content_type
    assert_equal "no-store", response.headers.fetch("cache-control")
    assert_equal 2, payload.fetch("minutes")
    assert_equal 2, payload.fetch("timestamps").length
    assert_equal 2, payload.fetch("labels").length
    assert_equal [0, 1], payload.dig("series", "enqueued")
    assert_equal [0, 1], payload.dig("series", "success")
    assert_equal [0, 0], payload.dig("series", "failure")
    assert_equal 1, payload.dig("totals", "enqueued")
    assert_equal 1, payload.dig("totals", "success")
    assert_equal "100.0%", payload.dig("totals", "success_rate")
    assert_match(/\A\d{4}-\d{2}-\d{2}T/, payload.fetch("generated_at"))
  end

  def test_metrics_json_validates_and_clamps_minutes
    invalid = @request.get("/metrics.json?minutes=nope")
    minimum = JSON.parse(@request.get("/metrics.json?minutes=0").body)

    assert_equal 400, invalid.status
    assert_equal({ "error" => "minutes must be an integer" }, JSON.parse(invalid.body))
    assert_equal 1, minimum.fetch("minutes")
    assert_equal 1, minimum.fetch("labels").length
  end

  def test_chart_assets_are_served_by_the_gem
    chart = @request.get("/assets/chart.umd.min.js")
    metrics = @request.get("/assets/metrics.js")

    assert_equal 200, chart.status
    assert_equal "text/javascript; charset=utf-8", chart.content_type
    assert_includes chart.body, "Chart.js v4.5.1"
    assert_equal "public, max-age=31536000, immutable", chart.headers.fetch("cache-control")

    assert_equal 200, metrics.status
    assert_equal "text/javascript; charset=utf-8", metrics.content_type
    assert_includes metrics.body, "POLL_INTERVAL = 5000"
    assert_includes metrics.body, "chart.update(\"none\")"
  end

  def test_metrics_assets_and_endpoint_honor_mount_prefix
    response = @request.get("/metrics", "SCRIPT_NAME" => "/working_bro")

    assert_includes response.body, 'data-metrics-url="/working_bro/metrics.json?minutes=60"'
    assert_includes response.body, 'src="/working_bro/assets/chart.umd.min.js"'
    assert_includes response.body, 'src="/working_bro/assets/metrics.js"'
  end

  def test_job_tables_have_page_based_navigation
    jids = 27.times.map do |index|
      @store.enqueue(job_class: "PagedJob#{index}", args: [], queue: "paged")
    end
    score = @store.redis_time + 600
    jids.each do |jid|
      @store.redis.zadd(@store.keys.scheduled, score, jid)
      @store.redis.zadd(@store.keys.retries, score, jid)
      @store.redis.zadd(@store.keys.dead, score, jid)
    end
    @store.register_process("paged-process")
    @store.redis.rpush(@store.keys.inflight("paged-process"), jids)

    %w[/queues/paged /busy /scheduled /retries /dead].each do |path|
      first_page = @request.get(path)
      second_page = @request.get("#{path}?page=2")

      assert_equal 25, first_page.body.scan(%r{href="/jobs/}).length, path
      assert_equal 2, second_page.body.scan(%r{href="/jobs/}).length, path
      assert_includes first_page.body, "Showing 1–25 of 27 jobs", path
      assert_includes second_page.body, "Showing 26–27 of 27 jobs", path
      assert_includes first_page.body, %(href="#{path}?page=2"), path
      assert_includes second_page.body, 'aria-current="page">2</span>', path
    end
  end

  def test_pagination_clamps_invalid_pages_and_honors_mount_prefix
    26.times do |index|
      @store.enqueue(job_class: "MountedPagedJob#{index}", args: [], queue: "mounted")
    end

    invalid = @request.get("/queues/mounted?page=nope")
    too_high = @request.get("/queues/mounted?page=999")
    mounted = @request.get("/queues/mounted", "SCRIPT_NAME" => "/working_bro")

    assert_includes invalid.body, "Showing 1–25 of 26 jobs"
    assert_includes too_high.body, "Showing 26–26 of 26 jobs"
    assert_includes mounted.body, 'href="/working_bro/queues/mounted?page=2"'
  end

  def test_job_created_time_shows_relative_and_readable_absolute_values
    jid = @store.enqueue(job_class: "TimestampJob", args: [], queue: "timestamps")
    created_at = @store.redis_time - (8 * 60)
    @store.redis.hset(@store.keys.job(jid), "created_at", created_at)
    expected_absolute = Time.at(created_at).utc.strftime("%b %e, %Y at %H:%M").gsub("  ", " ")

    response = @request.get("/queues/timestamps")

    assert_includes response.body, "8 minutes ago"
    assert_includes response.body, expected_absolute
    assert_includes response.body, 'class="job-time"'
    refute_includes response.body, Time.at(created_at).utc.iso8601(3)
  end

  def test_active_job_wrapper_shows_only_application_arguments
    active_job_id = "26409839-19c0-4a76-8ffb-f9b4ffc625a3"
    payload = {
      "job_class" => "TestJob",
      "job_id" => active_job_id,
      "provider_job_id" => nil,
      "queue_name" => "default",
      "priority" => nil,
      "arguments" => ["visible argument", { "record_id" => 42 }],
      "executions" => 0
    }
    jid = @store.enqueue(
      job_class: "WorkingBro::ActiveJobWrapper",
      args: [payload],
      queue: "default"
    )

    listing = @request.get("/queues/default")
    detail = @request.get("/jobs/#{jid}")

    [listing, detail].each do |response|
      assert_includes response.body, "TestJob"
      assert_includes response.body, "visible argument"
      assert_includes response.body, "record_id"
      refute_includes response.body, active_job_id
      refute_includes response.body, "provider_job_id"
      refute_includes response.body, "queue_name"
      refute_includes response.body, "executions"
    end
  end

  def test_job_class_dropdown_filters_ready_jobs_with_pagination
    selected_jids = 27.times.map do |index|
      @store.enqueue(job_class: "SelectedJob", args: [index], queue: "filtered")
    end
    other_jid = @store.enqueue(job_class: "OtherJob", args: [], queue: "filtered")

    first_page = @request.get("/queues/filtered?job_class=SelectedJob")
    second_page = @request.get("/queues/filtered?job_class=SelectedJob&page=2")

    assert_includes first_page.body, '<option value="SelectedJob" selected="selected">SelectedJob</option>'
    assert_includes first_page.body, "Showing 1–25 of 27 jobs"
    assert_includes second_page.body, "Showing 26–27 of 27 jobs"
    assert_equal 25, first_page.body.scan(%r{href="/jobs/}).length
    assert_equal 2, second_page.body.scan(%r{href="/jobs/}).length
    assert_includes second_page.body, selected_jids.first
    refute_includes first_page.body, other_jid
    refute_includes second_page.body, other_jid
    assert_includes first_page.body, "/queues/filtered?job_class=SelectedJob&amp;page=2"
  end

  def test_job_class_dropdown_filters_each_job_collection
    @store.register_process("filter-worker")

    busy_selected = @store.enqueue(job_class: "SelectedJob", args: ["busy"], queue: "busy-selected")
    busy_other = @store.enqueue(job_class: "OtherJob", args: ["busy"], queue: "busy-other")
    @store.reserve(queue: "busy-selected", process_id: "filter-worker")
    @store.reserve(queue: "busy-other", process_id: "filter-worker")

    scheduled_selected = @store.enqueue(job_class: "SelectedJob", args: ["scheduled"], queue: "scheduled", at: @store.redis_time + 600)
    scheduled_other = @store.enqueue(job_class: "OtherJob", args: ["scheduled"], queue: "scheduled", at: @store.redis_time + 600)

    retry_selected = @store.enqueue(job_class: "SelectedJob", args: ["retry"], queue: "retry-selected", max_retries: 1)
    retry_other = @store.enqueue(job_class: "OtherJob", args: ["retry"], queue: "retry-other", max_retries: 1)
    @store.fail(@store.reserve(queue: "retry-selected", process_id: "filter-worker"), RuntimeError.new("retry"), process_id: "filter-worker")
    @store.fail(@store.reserve(queue: "retry-other", process_id: "filter-worker"), RuntimeError.new("retry"), process_id: "filter-worker")

    dead_selected = @store.enqueue(job_class: "SelectedJob", args: ["dead"], queue: "dead-selected", max_retries: 0)
    dead_other = @store.enqueue(job_class: "OtherJob", args: ["dead"], queue: "dead-other", max_retries: 0)
    @store.fail(@store.reserve(queue: "dead-selected", process_id: "filter-worker"), RuntimeError.new("dead"), process_id: "filter-worker")
    @store.fail(@store.reserve(queue: "dead-other", process_id: "filter-worker"), RuntimeError.new("dead"), process_id: "filter-worker")

    {
      "/busy" => [busy_selected, busy_other],
      "/scheduled" => [scheduled_selected, scheduled_other],
      "/retries" => [retry_selected, retry_other],
      "/dead" => [dead_selected, dead_other]
    }.each do |path, (selected_jid, other_jid)|
      response = @request.get("#{path}?job_class=SelectedJob")

      assert_includes response.body, selected_jid, path
      refute_includes response.body, other_jid, path
      assert_includes response.body, "Showing 1–1 of 1 jobs", path
    end
  end

  def test_web_actions_are_default_deny_and_require_an_authenticator
    assert_raises(WorkingBro::ConfigurationError) do
      WorkingBro::Web.new(store: @store, actions: true)
    end

    jid = @store.enqueue(job_class: "ProtectedJob", args: [], queue: "default")
    response = @request.post("/jobs/#{jid}/cancel")

    assert_equal 405, response.status
    assert_equal "ready", @store.job(jid).fetch("state")
  end

  def test_authenticated_cancel_action_requires_csrf_and_honors_mount_prefix
    jid = @store.enqueue(job_class: "ActionJob", args: [], queue: "default")
    request = action_request
    headers = action_headers.merge("SCRIPT_NAME" => "/working_bro")
    page = request.get("/jobs/#{jid}", headers)
    token = authenticity_token(page.body)

    assert_includes page.body, "Cancel"
    assert_includes page.body, "/working_bro/jobs/#{jid}/cancel"
    assert_equal 403, request.post("/jobs/#{jid}/cancel", action_headers).status
    assert_equal 403, request.post("/jobs/#{jid}/cancel", action_headers.merge(params: { authenticity_token: "wrong" })).status

    response = request.post(
      "/jobs/#{jid}/cancel",
      headers.merge(params: { authenticity_token: token })
    )

    assert_equal 303, response.status
    assert_equal "/working_bro/jobs/#{jid}", response.headers.fetch("location")
    assert_equal "cancelled", @store.job(jid).fetch("state")
  end

  def test_unauthenticated_web_action_is_forbidden
    jid = @store.enqueue(job_class: "ProtectedJob", args: [], queue: "default")
    request = action_request
    page = request.get("/jobs/#{jid}", action_headers)
    token = authenticity_token(page.body)

    response = request.post(
      "/jobs/#{jid}/cancel",
      params: { authenticity_token: token }
    )

    assert_equal 403, response.status
    assert_equal "ready", @store.job(jid).fetch("state")
  end

  def test_authenticated_retry_and_delete_actions
    retry_jid = dead_job("RetryActionJob")
    request = action_request
    retry_page = request.get("/jobs/#{retry_jid}", action_headers)

    assert_includes retry_page.body, "Retry now"
    retry_response = request.post(
      "/jobs/#{retry_jid}/retry",
      action_headers.merge(params: { authenticity_token: authenticity_token(retry_page.body) })
    )
    assert_equal 303, retry_response.status
    assert_equal "ready", @store.job(retry_jid).fetch("state")

    delete_jid = dead_job("DeleteActionJob")
    delete_page = request.get("/jobs/#{delete_jid}", action_headers)
    delete_response = request.post(
      "/jobs/#{delete_jid}/delete",
      action_headers.merge(params: { authenticity_token: authenticity_token(delete_page.body) })
    )
    assert_equal 303, delete_response.status
    assert_nil @store.job(delete_jid)
  end

  def test_authenticated_queue_pause_and_unpause_actions
    @store.enqueue(job_class: "QueueActionJob", args: [], queue: "controllable")
    request = action_request
    page = request.get("/queues/controllable", action_headers)
    token = authenticity_token(page.body)

    assert_includes page.body, "Pause queue"
    paused = request.post(
      "/queues/controllable/pause",
      action_headers.merge(params: { authenticity_token: token })
    )
    assert_equal 303, paused.status
    assert @store.paused?("controllable")

    page = request.get("/queues/controllable", action_headers)
    assert_includes page.body, "Unpause queue"
    unpaused = request.post(
      "/queues/controllable/unpause",
      action_headers.merge(params: { authenticity_token: authenticity_token(page.body) })
    )
    assert_equal 303, unpaused.status
    refute @store.paused?("controllable")
  end

  def test_invalid_job_action_returns_conflict
    jid = @store.enqueue(job_class: "BusyActionJob", args: [], queue: "default")
    @store.reserve(queue: "default", process_id: "worker-1")
    request = action_request
    page = request.get("/jobs/#{jid}", action_headers)

    response = request.post(
      "/jobs/#{jid}/delete",
      action_headers.merge(params: { authenticity_token: authenticity_token(page.body) })
    )

    assert_equal 409, response.status
    assert_equal "reserved", @store.job(jid).fetch("state")
  end

  def test_sensitive_argument_keys_are_redacted_recursively
    jid = @store.enqueue(
      job_class: "SecretJob",
      args: [{
        "email" => "visible@example.com",
        "password" => "super-secret",
        "nested" => { "ACCESS_TOKEN" => "token-value" }
      }],
      queue: "default"
    )

    listing = @request.get("/queues/default")
    detail = @request.get("/jobs/#{jid}")

    [listing, detail].each do |response|
      assert_includes response.body, "visible@example.com"
      assert_includes response.body, "[FILTERED]"
      refute_includes response.body, "super-secret"
      refute_includes response.body, "token-value"
    end
    assert_equal "super-secret", @store.job(jid).fetch("args").first.fetch("password")
  end

  def test_custom_argument_filter_can_transform_display_without_changing_payload
    @store.configuration.argument_filter = lambda do |arguments|
      arguments.map { |value| value == "private" ? "[CUSTOM]" : value }
    end
    jid = @store.enqueue(job_class: "CustomFilterJob", args: ["public", "private"], queue: "default")

    response = @request.get("/jobs/#{jid}")

    assert_includes response.body, "public"
    assert_includes response.body, "[CUSTOM]"
    refute_includes response.body, "&quot;private&quot;"
    assert_equal ["public", "private"], @store.job(jid).fetch("args")
  end

  def test_failing_argument_filter_fails_closed
    @store.configuration.argument_filter = ->(_arguments) { raise "filter broke" }
    jid = @store.enqueue(job_class: "FailClosedFilterJob", args: ["must-not-leak"], queue: "default")

    response = @request.get("/jobs/#{jid}")

    assert_includes response.body, "[FILTERED]"
    refute_includes response.body, "must-not-leak"
  end

  private

  def action_request
    authenticator = ->(environment) { environment["HTTP_X_WORKING_BRO_ADMIN"] == "yes" }
    Rack::MockRequest.new(WorkingBro::Web.new(store: @store, actions: true, authenticator:))
  end

  def action_headers
    { "HTTP_X_WORKING_BRO_ADMIN" => "yes" }
  end

  def authenticity_token(body)
    match = body.match(/name="authenticity_token" value="([^"]+)"/)
    raise "authenticity token was not rendered" unless match

    match[1]
  end

  def dead_job(job_class)
    jid = @store.enqueue(job_class:, args: [], queue: "dead-actions", max_retries: 0)
    reservation = @store.reserve(queue: "dead-actions", process_id: "dead-action-worker")
    @store.fail(reservation, RuntimeError.new("dead"), process_id: "dead-action-worker")
    jid
  end
end
