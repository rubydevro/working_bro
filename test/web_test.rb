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
    assert_includes response.body, 'class="chart-line chart-enqueued"'
    assert_includes response.body, 'class="chart-line chart-success"'
    assert_includes response.body, 'class="chart-line chart-failure"'
    assert_includes response.body, "Throughput"
    assert_includes response.body, "Succeeded"
    assert_includes response.body, "Failed attempts"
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
    selected_jids = 27.times.map do
      @store.enqueue(job_class: "SelectedJob", args: [], queue: "filtered")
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

    busy_selected = @store.enqueue(job_class: "SelectedJob", args: [], queue: "busy-selected")
    busy_other = @store.enqueue(job_class: "OtherJob", args: [], queue: "busy-other")
    @store.reserve(queue: "busy-selected", process_id: "filter-worker")
    @store.reserve(queue: "busy-other", process_id: "filter-worker")

    scheduled_selected = @store.enqueue(job_class: "SelectedJob", args: [], queue: "scheduled", at: @store.redis_time + 600)
    scheduled_other = @store.enqueue(job_class: "OtherJob", args: [], queue: "scheduled", at: @store.redis_time + 600)

    retry_selected = @store.enqueue(job_class: "SelectedJob", args: [], queue: "retry-selected", max_retries: 1)
    retry_other = @store.enqueue(job_class: "OtherJob", args: [], queue: "retry-other", max_retries: 1)
    @store.fail(@store.reserve(queue: "retry-selected", process_id: "filter-worker"), RuntimeError.new("retry"), process_id: "filter-worker")
    @store.fail(@store.reserve(queue: "retry-other", process_id: "filter-worker"), RuntimeError.new("retry"), process_id: "filter-worker")

    dead_selected = @store.enqueue(job_class: "SelectedJob", args: [], queue: "dead-selected", max_retries: 0)
    dead_other = @store.enqueue(job_class: "OtherJob", args: [], queue: "dead-other", max_retries: 0)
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
end
