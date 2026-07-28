# frozen_string_literal: true

require "json"
require "openssl"
require "rack"
require "time"
require "working_bro"

module WorkingBro
  class Web
    JOBS_PAGE_SIZE = 25
    EVENTS_LIMIT = 200
    METRICS_MINUTES = 60
    MAX_METRICS_MINUTES = 1_440
    ASSET_ROOT = File.expand_path("web/assets", __dir__)
    ASSETS = {
      "/assets/chart.umd.min.js" => ["chart.umd.min.js", "text/javascript; charset=utf-8"],
      "/assets/metrics.js" => ["metrics.js", "text/javascript; charset=utf-8"]
    }.freeze
    NAVIGATION = [
      ["Overview", "/"],
      ["Queues", "/queues"],
      ["Busy", "/busy"],
      ["Scheduled", "/scheduled"],
      ["Retries", "/retries"],
      ["Dead", "/dead"],
      ["Processes", "/processes"],
      ["Metrics", "/metrics"],
      ["Events", "/events"]
    ].freeze

    class << self
      def call(environment)
        new.call(environment)
      end
    end

    def initialize(store: nil, actions: false, authenticator: nil)
      raise ConfigurationError, "web actions require an authenticator" if actions && !authenticator

      @provided_store = store
      @actions = actions
      @authenticator = authenticator
      @csrf_secret = SecureRandom.hex(32)
    end

    def call(environment)
      request = Rack::Request.new(environment)
      return action_response(request) if request.post?
      return response(405, "Method Not Allowed", request) unless request.get?
      return asset_response(request.path_info) if ASSETS.key?(request.path_info)
      return metrics_json_response(request) if request.path_info == "/metrics.json"
      return health_response(request.path_info) if request.path_info.start_with?("/health")

      title, content = route(request)
      response(200, layout(title, content, request), request)
    rescue StandardError => error
      WorkingBro.logger.error("WorkingBro Web failed: #{error.class}: #{error.message}")
      response(500, error_page(error), request)
    end

    private

    def store
      @provided_store || WorkingBro.store
    end

    def route(request)
      path = request.path_info
      case path
      when "", "/"
        ["Overview", overview_page]
      when "/queues"
        ["Queues", queues_page(request)]
      when %r{\A/queues/(.+)\z}
        queue = Rack::Utils.unescape_path(Regexp.last_match(1))
        ["Queue: #{queue}", queue_page(queue, request)]
      when "/busy"
        job_class = job_class_filter(request)
        total = store.busy_size(job_class:)
        pagination = pagination_for(request, total)
        jobs = store.busy_jobs(job_class:, offset: pagination.fetch(:offset), limit: JOBS_PAGE_SIZE)
        ["Busy", jobs_page(jobs, request, pagination:, job_class:,
          extra_columns: ["Worker", ->(job) { job["worker_process_id"] }])]
      when "/scheduled"
        job_class = job_class_filter(request)
        total = store.scheduled_size(job_class:)
        pagination = pagination_for(request, total)
        ["Scheduled", jobs_page(store.scheduled_jobs(offset: pagination.fetch(:offset), limit: JOBS_PAGE_SIZE, job_class:), request,
          pagination:, job_class:, extra_columns: ["Due", ->(job) { timestamp(job["set_score"]) }])]
      when "/retries"
        job_class = job_class_filter(request)
        total = store.retry_size(job_class:)
        pagination = pagination_for(request, total)
        ["Retries", jobs_page(store.retry_jobs(offset: pagination.fetch(:offset), limit: JOBS_PAGE_SIZE, job_class:), request,
          pagination:, job_class:, include_error: true, extra_columns: ["Retry at", ->(job) { timestamp(job["set_score"]) }])]
      when "/dead"
        job_class = job_class_filter(request)
        total = store.dead_size(job_class:)
        pagination = pagination_for(request, total)
        ["Dead", jobs_page(store.dead_jobs(offset: pagination.fetch(:offset), limit: JOBS_PAGE_SIZE, job_class:), request,
          pagination:, job_class:, include_error: true, extra_columns: ["Died at", ->(job) { timestamp(job["set_score"]) }])]
      when "/processes"
        ["Processes", processes_page]
      when "/metrics"
        ["Metrics", metrics_page(request)]
      when "/events"
        ["Events", events_page(request)]
      when %r{\A/jobs/([a-zA-Z0-9_-]+)\z}
        jid = Regexp.last_match(1)
        job = store.job(jid)
        raise NotFound, "Job #{jid} was not found" unless job

        ["Job: #{jid}", job_page(job, request)]
      else
        raise NotFound, "Page not found"
      end
    rescue NotFound => error
      ["Not Found", "<h1>Not Found</h1><p>#{h(error.message)}</p>"]
    end

    def overview_page
      queue_rows = store.queue_names.map do |queue|
        [h(queue), number(store.queue_size(queue)), store.paused?(queue) ? "paused" : "active"]
      end
      counts = {
        "Ready" => store.queue_names.sum { |queue| store.queue_size(queue) },
        "Busy" => store.busy_jobs.length,
        "Scheduled" => store.redis.zcard(store.keys.scheduled),
        "Retries" => store.redis.zcard(store.keys.retries),
        "Dead" => store.redis.zcard(store.keys.dead),
        "Processes" => store.redis.zcard(store.keys.processes)
      }
      cards = counts.map do |label, value|
        tone = case label
               when "Dead", "Retries" then "danger"
               when "Processes" then "healthy"
               else "default"
               end
        %(<div class="stat-card #{tone}"><span>#{h(label)}</span><strong>#{number(value)}</strong></div>)
      end.join

      <<~HTML
        <div class="cards">#{cards}</div>
        <div class="section-heading"><div><h2>Queues</h2><p>Live queue sizes and status</p></div></div>
        #{table(["Queue", "Ready", "Status"], queue_rows)}
        <div class="section-heading"><div><h2>Recent events</h2><p>Latest job lifecycle transitions</p></div></div>
        #{events_table(store.recent_events(limit: 20), nil)}
      HTML
    end

    def queues_page(request)
      rows = store.queue_names.map do |queue|
        [
          link(queue, request, "/queues/#{path_escape(queue)}"),
          number(store.queue_size(queue)),
          store.paused?(queue) ? badge("paused", "warning") : badge("active", "success")
        ]
      end
      "<h1>Queues</h1>#{table(["Queue", "Ready jobs", "Status"], rows)}"
    end

    def queue_page(queue, request)
      job_class = job_class_filter(request)
      total = store.queue_size(queue, job_class:)
      pagination = pagination_for(request, total)
      jobs = store.queued_jobs(queue, offset: pagination.fetch(:offset), limit: JOBS_PAGE_SIZE, job_class:)
      <<~HTML
        <h1>#{h(queue)}</h1>
        <p>#{number(total)} #{job_class ? "matching " : ""}ready jobs.</p>
        #{queue_actions(request, queue)}
        #{jobs_page(jobs, request, pagination:, job_class:)}
      HTML
    end

    def jobs_page(jobs, request, pagination: nil, job_class: nil, include_error: false, extra_columns: nil)
      headers = ["Job ID", "Class", "Queue", "State", "Created", "Arguments"]
      headers << extra_columns.first if extra_columns
      headers << "Last error" if include_error
      now = store.redis_time
      rows = jobs.map do |job|
        row = [
          link(job.fetch("jid"), request, "/jobs/#{job.fetch("jid")}"),
          h(display_class(job)),
          h(job["queue"]),
          badge(job["state"]),
          friendly_timestamp(job["created_at"], now:),
          h(argument_summary(job))
        ]
        row << h(extra_columns.last.call(job)) if extra_columns
        row << h([job["error_class"], job["error_message"]].compact.join(": ")) if include_error
        row
      end
      content = jobs.empty? ? empty_state("No jobs found.") : table(headers, rows)
      pagination_html = pagination ? pagination_controls(request, pagination) : ""
      "#{job_class_filter_form(request, job_class)}#{content}#{pagination_html}"
    end

    def processes_page
      now = store.redis_time
      rows = store.processes.map do |process|
        heartbeat = Float(process["heartbeat_at"] || 0)
        [
          h(process["process_id"]),
          h(process["hostname"]),
          h(process["pid"]),
          h(process["status"]),
          h(process["version"]),
          h(process["release_id"]),
          h(process["environment"]),
          h(process["queues"]),
          h(process["concurrency"]),
          number(process["inflight_count"]),
          "#{format("%.1f", now - heartbeat)}s ago"
        ]
      end
      "<h1>Processes</h1>#{table([
        "Process ID", "Host", "PID", "Status", "Version", "Release",
        "Environment", "Queues", "Concurrency", "Busy", "Last heartbeat"
      ], rows)}"
    end

    def metrics_page(request)
      metrics = store.minute_metrics(minutes: METRICS_MINUTES).reverse
      payload = metrics_payload(minutes: METRICS_MINUTES)
      totals = payload.fetch("totals")
      summary_cards = [
        ["Enqueued", totals.fetch("enqueued"), "default"],
        ["Succeeded", totals.fetch("success"), "healthy"],
        ["Failed attempts", totals.fetch("failure"), "danger"],
        ["Success rate", totals.fetch("success_rate"), "healthy"]
      ].map do |label, value, tone|
        rendered_value = value.is_a?(Numeric) ? number(value) : h(value)
        metric_key = { "Enqueued" => "enqueued", "Succeeded" => "success", "Failed attempts" => "failure", "Success rate" => "success-rate" }.fetch(label)
        %(<div class="stat-card #{tone}"><span>#{h(label)} · 60 min</span><strong data-metric-total="#{metric_key}">#{rendered_value}</strong></div>)
      end.join
      rows = metrics.map do |metric|
        finished = metric.fetch("success") + metric.fetch("failure")
        success_rate = finished.zero? ? "" : "#{format("%.1f", (metric.fetch("success").to_f / finished) * 100)}%"
        average_execution = finished.zero? ? "" : format("%.3fs", metric.fetch("execution_seconds") / finished)
        average_latency = finished.zero? ? "" : format("%.3fs", metric.fetch("queue_latency_seconds") / finished)
        [
          timestamp(metric.fetch("bucket")),
          h(metric.fetch("queue")),
          number(metric.fetch("enqueued")),
          number(metric.fetch("success")),
          number(metric.fetch("failure")),
          number(finished),
          success_rate,
          average_execution,
          average_latency
        ]
      end
      content = metrics.empty? ? empty_state("No metrics recorded in the last 60 minutes.") :
        table([
          "Minute", "Queue", "Enqueued", "Succeeded", "Failed attempts",
          "Finished", "Success rate", "Avg execution", "Avg queue latency"
        ], rows)
      <<~HTML
        <h1>Metrics</h1>
        <p>Per-minute counters for the last 60 minutes. Failed attempts include jobs that will retry.</p>
        <div class="cards metric-cards">#{summary_cards}</div>
        #{metrics_chart(request)}
        <div class="section-heading"><div><h2>Per-queue counters</h2><p>Non-empty minute buckets grouped by queue</p></div></div>
        #{content}
      HTML
    end

    def metrics_timeline(minutes:)
      rows = store.minute_metrics(minutes:, include_empty: true)
      if rows.empty?
        final_bucket = (store.redis_time / 60).floor * 60
        return minutes.times.map do |index|
          {
            "bucket" => final_bucket - ((minutes - index - 1) * 60),
            "enqueued" => 0,
            "success" => 0,
            "failure" => 0
          }
        end
      end

      rows.group_by { |row| row.fetch("bucket") }.sort.map do |bucket, bucket_rows|
        {
          "bucket" => bucket,
          "enqueued" => bucket_rows.sum { |row| row.fetch("enqueued") },
          "success" => bucket_rows.sum { |row| row.fetch("success") },
          "failure" => bucket_rows.sum { |row| row.fetch("failure") }
        }
      end
    end

    def metrics_chart(request)
      metrics_url = "#{request.script_name}/metrics.json?minutes=#{METRICS_MINUTES}"
      <<~HTML
        <section class="chart-panel">
          <header class="chart-header">
            <div>
              <h2>Throughput</h2>
              <p>Jobs enqueued and execution outcomes, refreshed every 5 seconds</p>
              <span class="metrics-status" data-metrics-status data-state="loading" aria-live="polite">Loading live metrics…</span>
            </div>
            <div class="chart-legend">
              <span><i class="legend-line enqueued"></i>Enqueued</span>
              <span><i class="legend-line succeeded"></i>Succeeded</span>
              <span><i class="legend-line failed"></i>Failed attempts</span>
            </div>
          </header>
          <div class="chart-wrap">
            <canvas class="metrics-chart" data-working-bro-metrics data-metrics-url="#{h(metrics_url)}" role="img" aria-label="WorkingBro enqueue, success, and failure throughput over the last 60 minutes">
              Live job throughput chart.
            </canvas>
          </div>
        </section>
      HTML
    end

    def metrics_payload(minutes:)
      timeline = metrics_timeline(minutes:)
      totals = timeline.each_with_object({ "enqueued" => 0, "success" => 0, "failure" => 0 }) do |point, sum|
        sum.each_key { |key| sum[key] += point.fetch(key) }
      end
      finished = totals.fetch("success") + totals.fetch("failure")
      totals["success_rate"] = finished.zero? ? "—" : "#{format("%.1f", (totals.fetch("success").to_f / finished) * 100)}%"
      {
        "generated_at" => Time.at(store.redis_time).utc.iso8601(3),
        "minutes" => minutes,
        "timestamps" => timeline.map { |point| point.fetch("bucket") },
        "labels" => timeline.map { |point| Time.at(point.fetch("bucket")).utc.strftime("%H:%M") },
        "series" => {
          "enqueued" => timeline.map { |point| point.fetch("enqueued") },
          "success" => timeline.map { |point| point.fetch("success") },
          "failure" => timeline.map { |point| point.fetch("failure") }
        },
        "totals" => totals
      }
    end

    def events_page(request)
      events = store.recent_events(limit: EVENTS_LIMIT)
      "<h1>Lifecycle events</h1><p>Showing the latest #{EVENTS_LIMIT} events.</p>#{events_table(events, request)}"
    end

    def events_table(events, request)
      rows = events.map do |event|
        jid = event["jid"]
        [
          h(event["event_id"]),
          badge(event["type"]),
          request && jid ? link(jid, request, "/jobs/#{jid}") : h(jid),
          h(event["attempt_id"]),
          h(event["queue"]),
          timestamp(event["at"])
        ]
      end
      events.empty? ? empty_state("No lifecycle events yet.") : table(["Event ID", "Type", "Job ID", "Attempt", "Queue", "Time"], rows)
    end

    def job_page(job, request)
      jid = job.fetch("jid")
      attempts = store.attempts_for(jid)
      attempt_rows = attempts.map do |attempt|
        [
          h(attempt["attempt_id"]),
          badge(attempt["state"]),
          h(attempt["process_id"]),
          timestamp(attempt["reserved_at"]),
          timestamp(attempt["finished_at"]),
          h([attempt["error_class"], attempt["error_message"]].compact.join(": "))
        ]
      end
      metadata = job.sort.map do |key, value|
        next if key == "args"

        "<dt>#{h(key)}</dt><dd>#{h(value)}</dd>"
      end.compact.join
      args = JSON.pretty_generate(display_arguments(job))

      <<~HTML
        <h1>#{h(display_class(job))}</h1>
        <p>Job <code>#{h(jid)}</code> #{badge(job["state"])}</p>
        #{job_actions(request, job)}
        <dl>#{metadata}</dl>
        <h2>Arguments</h2>
        <pre>#{h(args)}</pre>
        <h2>Attempts</h2>
        #{attempt_rows.empty? ? empty_state("No retained attempt records.") : table(["Attempt ID", "State", "Process", "Reserved", "Finished", "Error"], attempt_rows)}
        <h2>Lifecycle</h2>
        #{events_table(store.events_for(jid), request)}
      HTML
    end

    def layout(title, content, request)
      scripts = if request.path_info == "/metrics"
                  <<~HTML
                    <script src="#{h(request.script_name)}/assets/chart.umd.min.js" defer></script>
                    <script src="#{h(request.script_name)}/assets/metrics.js" defer></script>
                  HTML
                else
                  ""
                end
      navigation = NAVIGATION.map do |label, path|
        active = request.path_info == path || (path != "/" && request.path_info.start_with?("#{path}/"))
        count = navigation_count(path)
        <<~HTML
          <a class="nav-box #{active ? "active" : ""}" href="#{h(request.script_name)}#{h(path)}">
            <span class="nav-icon">#{navigation_icon(path)}</span>
            <span class="nav-label">#{h(label)}</span>
            #{count.nil? ? "" : %(<span class="nav-count">#{number(count)}</span>)}
          </a>
        HTML
      end.join
      <<~HTML
        <!doctype html>
        <html lang="en">
          <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <title>#{h(title)} · WorkingBro</title>
            <style>
              *, *::before, *::after { box-sizing: border-box; }
              :root {
                color-scheme: dark;
                --bg: #0c1020;
                --header: rgba(10, 14, 28, .84);
                --surface: rgba(255, 255, 255, .025);
                --surface-2: rgba(255, 255, 255, .045);
                --border: rgba(255, 255, 255, .065);
                --border-2: rgba(255, 255, 255, .1);
                --row: rgba(255, 255, 255, .045);
                --text: #dde4f5;
                --muted: #65739a;
                --muted-2: #3a445e;
                --accent: #7c6dfa;
                --accent-light: #a78bfa;
                --accent-dim: rgba(124, 109, 250, .12);
                --green: #2ecc7a;
                --red: #f04f54;
                --orange: #f5a623;
                font-family: Inter, ui-sans-serif, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
                font-size: 13px;
              }
              html, body { min-height: 100%; }
              body {
                margin: 0;
                color: var(--text);
                background:
                  radial-gradient(ellipse at 75% 5%, rgba(100, 90, 220, .16) 0, rgba(60, 80, 180, .07) 28%, transparent 62%),
                  var(--bg);
              }
              * { scrollbar-width: thin; scrollbar-color: rgba(255, 255, 255, .1) transparent; }
              a { color: var(--accent-light); text-decoration: none; }
              a:hover { color: #c1b7ff; }
              .topbar {
                position: sticky;
                top: 0;
                z-index: 20;
                height: 53px;
                display: flex;
                align-items: center;
                gap: 14px;
                padding: 0 24px;
                border-bottom: 1px solid var(--row);
                background: var(--header);
                backdrop-filter: blur(12px);
              }
              .brand { display: flex; align-items: center; gap: 9px; font-size: 15px; font-weight: 700; letter-spacing: -.4px; }
              .brand-mark {
                width: 24px;
                height: 24px;
                display: grid;
                grid-template-columns: 4px 4px;
                place-content: center;
                gap: 3px;
                border-radius: 6px;
                background: linear-gradient(135deg, var(--accent), var(--accent-light));
                box-shadow: 0 0 14px rgba(124, 109, 250, .45);
              }
              .brand-mark i { display: block; width: 4px; height: 11px; border-radius: 1px; background: #fff; }
              .brand-mark i:last-child { opacity: .55; }
              .page-title { color: var(--muted); font-size: 13px; font-weight: 500; margin-left: 8px; }
              .topbar-spacer { flex: 1; }
              .live { display: flex; align-items: center; gap: 7px; color: var(--green); font-size: 11.5px; }
              .live-dot { width: 6px; height: 6px; border-radius: 50%; background: var(--green); box-shadow: 0 0 7px var(--green); }
              .avatar {
                width: 28px;
                height: 28px;
                display: grid;
                place-items: center;
                border-radius: 50%;
                background: linear-gradient(135deg, #4a3fa0, var(--accent));
                color: white;
                font-size: 10px;
                font-weight: 700;
              }
              .shell { min-height: calc(100vh - 53px); }
              .nav-grid {
                display: grid;
                grid-template-columns: repeat(auto-fit, minmax(132px, 1fr));
                gap: 10px;
                padding: 20px 28px 0;
              }
              .nav-box {
                min-width: 0;
                display: flex;
                align-items: center;
                gap: 10px;
                padding: 13px 15px;
                color: var(--text);
                background: var(--surface);
                border: 1px solid var(--border);
                border-radius: 8px;
                transition: border-color .12s, background .12s, color .12s;
              }
              .nav-box:hover { color: var(--text); background: var(--surface-2); border-color: var(--border-2); }
              .nav-box.active { color: var(--accent); background: var(--accent-dim); border-color: rgba(124, 109, 250, .32); }
              .nav-icon { width: 15px; height: 15px; display: grid; place-items: center; color: var(--muted); }
              .nav-box.active .nav-icon { color: var(--accent); }
              .nav-icon svg { width: 15px; height: 15px; }
              .nav-label { min-width: 0; flex: 1; font-size: 12.5px; font-weight: 600; }
              .nav-count { color: var(--muted); font: 700 10.5px ui-monospace, SFMono-Regular, Menlo, monospace; }
              .nav-box.active .nav-count { color: var(--accent); }
              main { max-width: 1500px; margin: 0 auto; padding: 20px 28px 48px; }
              h1 { margin: 0 0 14px; font-size: 20px; letter-spacing: -.35px; }
              h2 { margin: 0; font-size: 14px; font-weight: 600; }
              p { color: var(--muted); }
              .section-heading { display: flex; align-items: center; margin: 24px 0 10px; }
              .section-heading p { margin: 3px 0 0; font-size: 11.5px; }
              .cards {
                display: grid;
                grid-template-columns: repeat(auto-fit, minmax(145px, 1fr));
                gap: 12px;
                margin-bottom: 24px;
              }
              .stat-card {
                min-height: 90px;
                display: flex;
                flex-direction: column;
                justify-content: center;
                gap: 8px;
                padding: 16px 18px;
                border: 1px solid var(--border);
                border-radius: 8px;
                background: var(--surface);
              }
              .stat-card span { order: -1; color: var(--muted); font-size: 10.5px; text-transform: uppercase; letter-spacing: .65px; }
              .stat-card strong { font: 700 24px ui-monospace, SFMono-Regular, Menlo, monospace; }
              .stat-card.danger strong { color: var(--red); }
              .stat-card.healthy strong { color: var(--green); }
              .metric-cards { margin-top: 20px; }
              .chart-panel {
                overflow: hidden;
                margin-bottom: 24px;
                border: 1px solid var(--border);
                border-radius: 10px;
                background: var(--surface);
              }
              .chart-header {
                display: flex;
                align-items: center;
                gap: 18px;
                padding: 16px 20px;
                border-bottom: 1px solid var(--row);
              }
              .chart-header > div:first-child { flex: 1; }
              .chart-header p { margin: 3px 0 0; font-size: 11.5px; }
              .metrics-status { display: block; margin-top: 5px; color: var(--muted); font-size: 10.5px; }
              .metrics-status[data-state="ready"] { color: var(--green); }
              .metrics-status[data-state="error"] { color: var(--red); }
              .chart-legend { display: flex; align-items: center; gap: 17px; color: var(--muted); font-size: 11px; }
              .chart-legend span { display: flex; align-items: center; gap: 7px; white-space: nowrap; }
              .legend-line { width: 18px; height: 2px; display: inline-block; border-radius: 2px; }
              .legend-line.enqueued { background: var(--accent); }
              .legend-line.succeeded { background: var(--green); }
              .legend-line.failed { background: var(--red); }
              .chart-wrap { position: relative; height: 300px; padding: 14px 18px 8px; }
              .metrics-chart { display: block; width: 100% !important; height: 100% !important; }
              .panel-table {
                overflow: auto;
                margin-bottom: 14px;
                border: 1px solid var(--border);
                border-radius: 10px;
                background: var(--surface);
              }
              table { width: 100%; border-collapse: collapse; font-size: 12px; }
              th {
                padding: 9px 20px;
                color: var(--muted);
                background: rgba(255, 255, 255, .012);
                border-bottom: 1px solid var(--row);
                font-size: 10px;
                font-weight: 600;
                letter-spacing: .7px;
                text-align: left;
                text-transform: uppercase;
                white-space: nowrap;
              }
              td {
                max-width: 420px;
                padding: 11px 20px;
                border-bottom: 1px solid var(--row);
                vertical-align: middle;
                overflow-wrap: anywhere;
              }
              tbody tr:last-child td { border-bottom: 0; }
              tbody tr:hover { background: rgba(124, 109, 250, .045); }
              td code, td:first-child a { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 11px; }
              .job-time { display: flex; flex-direction: column; gap: 3px; min-width: 128px; }
              .time-relative { color: var(--text); font-weight: 600; white-space: nowrap; }
              .time-absolute { color: var(--muted); font-size: 10.5px; white-space: nowrap; }
              .job-filters {
                display: flex;
                align-items: end;
                gap: 8px;
                margin: 0 0 12px;
              }
              .filter-field { display: flex; flex-direction: column; gap: 5px; }
              .filter-field label {
                color: var(--muted);
                font-size: 9.5px;
                font-weight: 600;
                letter-spacing: .65px;
                text-transform: uppercase;
              }
              .filter-field select, .filter-button, .filter-clear {
                height: 32px;
                padding: 0 11px;
                color: var(--text);
                background: var(--surface);
                border: 1px solid var(--border-2);
                border-radius: 6px;
                font: 600 11px Inter, ui-sans-serif, sans-serif;
              }
              .filter-field select { min-width: 220px; color-scheme: dark; }
              .filter-button { cursor: pointer; background: var(--accent); border-color: var(--accent); }
              .filter-button:hover { background: var(--accent-light); }
              .filter-clear { display: inline-flex; align-items: center; color: var(--muted); }
              .actions { display: flex; align-items: center; flex-wrap: wrap; gap: 8px; margin: 0 0 16px; }
              .action-form { margin: 0; }
              .action-button {
                height: 32px;
                padding: 0 12px;
                color: var(--text);
                background: var(--surface);
                border: 1px solid var(--border-2);
                border-radius: 6px;
                cursor: pointer;
                font: 600 11px Inter, ui-sans-serif, sans-serif;
              }
              .action-button:hover { background: var(--surface-2); }
              .action-button.warning { color: var(--orange); border-color: rgba(245, 166, 35, .3); }
              .action-button.danger { color: var(--red); border-color: rgba(240, 79, 84, .3); }
              .action-button.success { color: var(--green); border-color: rgba(46, 204, 122, .3); }
              .pagination {
                min-height: 34px;
                display: flex;
                align-items: center;
                gap: 5px;
                margin: 0 0 24px;
              }
              .pagination-summary { margin-right: auto; color: var(--muted); font-size: 11px; }
              .page-link, .page-current, .page-disabled {
                min-width: 30px;
                height: 30px;
                display: inline-grid;
                place-items: center;
                padding: 0 9px;
                border: 1px solid var(--border);
                border-radius: 6px;
                background: var(--surface);
                color: var(--muted);
                font-size: 11px;
                font-weight: 600;
              }
              .page-link:hover { color: var(--text); border-color: var(--border-2); background: var(--surface-2); }
              .page-current { color: white; border-color: rgba(124, 109, 250, .48); background: var(--accent); }
              .page-disabled { opacity: .36; }
              .page-gap { min-width: 22px; color: var(--muted); text-align: center; }
              .badge {
                display: inline-block;
                padding: 2px 9px;
                color: var(--muted);
                background: rgba(255, 255, 255, .055);
                border: 1px solid transparent;
                border-radius: 20px;
                font-size: 10.5px;
                white-space: nowrap;
              }
              .badge.success { color: var(--green); background: rgba(46, 204, 122, .1); border-color: rgba(46, 204, 122, .18); }
              .badge.warning { color: var(--orange); background: rgba(245, 166, 35, .1); border-color: rgba(245, 166, 35, .18); }
              .badge.danger { color: var(--red); background: rgba(240, 79, 84, .1); border-color: rgba(240, 79, 84, .18); }
              code, pre { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
              code { color: var(--accent-light); }
              pre {
                padding: 16px 18px;
                overflow: auto;
                color: #b9c4e2;
                background: var(--surface);
                border: 1px solid var(--border);
                border-radius: 8px;
                line-height: 1.55;
              }
              dl {
                display: grid;
                grid-template-columns: minmax(140px, 220px) 1fr;
                gap: 0;
                margin: 0 0 24px;
                overflow: hidden;
                border: 1px solid var(--border);
                border-radius: 8px;
                background: var(--surface);
              }
              dt, dd { padding: 9px 14px; border-bottom: 1px solid var(--row); overflow-wrap: anywhere; }
              dt { color: var(--muted); font-size: 10.5px; font-weight: 600; letter-spacing: .4px; text-transform: uppercase; }
              dd { margin: 0; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 11.5px; }
              .empty { margin: 0 0 24px; padding: 46px 20px; color: var(--muted); text-align: center; border: 1px dashed var(--border-2); border-radius: 8px; }
              @media (max-width: 760px) {
                .topbar { padding: 0 16px; }
                .page-title { display: none; }
                .nav-grid { grid-template-columns: repeat(2, 1fr); padding: 14px 16px 0; }
                main { padding: 16px 16px 40px; }
                th, td { padding: 9px 12px; }
                .chart-header { align-items: flex-start; flex-direction: column; }
                .chart-legend { flex-wrap: wrap; }
                .chart-wrap { height: 260px; }
                .job-filters { align-items: stretch; flex-direction: column; }
                .filter-field select { width: 100%; min-width: 0; }
                .filter-button, .filter-clear { justify-content: center; }
                .pagination { flex-wrap: wrap; }
                .pagination-summary { width: 100%; margin: 0 0 5px; }
                dl { grid-template-columns: 1fr; }
                dt { border-bottom: 0; padding-bottom: 2px; }
                dd { padding-top: 2px; }
              }
            </style>
          </head>
          <body>
            <header class="topbar">
              <div class="brand">
                <span class="brand-mark"><i></i><i></i></span>
                <span>Working Bro</span>
              </div>
              <span class="page-title">#{h(title)}</span>
              <span class="topbar-spacer"></span>
              <span class="live"><i class="live-dot"></i>Live</span>
              <span class="avatar">WB</span>
            </header>
            <div class="shell">
              <nav class="nav-grid">#{navigation}</nav>
              <main>#{content}</main>
            </div>
            #{scripts}
          </body>
        </html>
      HTML
    end

    def response(status, body, _request)
      [
        status,
        {
          "content-type" => "text/html; charset=utf-8",
          "content-length" => body.bytesize.to_s,
          "cache-control" => "no-store"
        },
        [body]
      ]
    end

    def asset_response(path)
      filename, content_type = ASSETS.fetch(path)
      body = File.binread(File.join(ASSET_ROOT, filename))
      [
        200,
        {
          "content-type" => content_type,
          "content-length" => body.bytesize.to_s,
          "cache-control" => "public, max-age=31536000, immutable"
        },
        [body]
      ]
    end

    def action_response(request)
      return response(405, "Web actions are disabled", request) unless @actions
      return response(403, "Forbidden", request) unless authenticated?(request)
      return response(403, "Invalid authenticity token", request) unless valid_csrf_token?(request)

      path = request.path_info
      redirect_path = "/"
      result = nil
      expected_results = []
      case path
      when %r{\A/jobs/([a-zA-Z0-9_-]+)/cancel\z}
        jid = Regexp.last_match(1)
        result = store.cancel(jid)
        expected_results = %i[cancelled cancel_requested]
        redirect_path = "/jobs/#{jid}"
      when %r{\A/jobs/([a-zA-Z0-9_-]+)/retry\z}
        jid = Regexp.last_match(1)
        result = store.retry_dead(jid)
        expected_results = [:retried]
        redirect_path = "/jobs/#{jid}"
      when %r{\A/jobs/([a-zA-Z0-9_-]+)/delete\z}
        result = store.delete_job(Regexp.last_match(1))
        expected_results = [:deleted]
        redirect_path = "/dead"
      when %r{\A/queues/(.+)/(pause|unpause)\z}
        action = Regexp.last_match(2)
        queue = Rack::Utils.unescape_path(Regexp.last_match(1))
        action == "pause" ? store.pause(queue) : store.unpause(queue)
        result = action.to_sym
        expected_results = %i[pause unpause]
        redirect_path = "/queues/#{path_escape(queue)}"
      else
        return response(404, "Action not found", request)
      end
      return response(404, "Job not found", request) if result == :missing
      return response(409, "Action is not valid for the current job state", request) unless expected_results.include?(result)

      [
        303,
        {
          "location" => "#{request.script_name}#{redirect_path}",
          "content-type" => "text/html; charset=utf-8",
          "content-length" => "0",
          "cache-control" => "no-store"
        },
        []
      ]
    end

    def metrics_json_response(request)
      minutes = Integer(request.params.fetch("minutes", METRICS_MINUTES))
      minutes = [[minutes, 1].max, MAX_METRICS_MINUTES].min
      body = JSON.generate(metrics_payload(minutes:))
      [
        200,
        {
          "content-type" => "application/json; charset=utf-8",
          "content-length" => body.bytesize.to_s,
          "cache-control" => "no-store"
        },
        [body]
      ]
    rescue ArgumentError, TypeError
      body = JSON.generate("error" => "minutes must be an integer")
      [
        400,
        {
          "content-type" => "application/json; charset=utf-8",
          "content-length" => body.bytesize.to_s,
          "cache-control" => "no-store"
        },
        [body]
      ]
    end

    def health_response(path)
      return json_response(404, "status" => "not_found") unless %w[/health /health/live /health/ready].include?(path)
      return json_response(200, "status" => "ok", "version" => WorkingBro::VERSION) if path == "/health/live"

      payload = store.health
      if store.configuration.outbox_enabled
        outbox = Outbox.health(configuration: store.configuration)
        payload["outbox"] = outbox
      end
      payload["invariants"] = store.check_invariants(limit: 200).length
      ready = payload["redis"] == "ok" &&
        payload["stale_processes"].zero? &&
        payload["invariants"].zero? &&
        (!payload["outbox"] || (
          payload.dig("outbox", "database") == "ok" &&
          payload.dig("outbox", "oldest_age").to_f <= store.configuration.health_outbox_max_age
        ))
      payload["status"] = ready ? "ok" : "error"
      json_response(ready ? 200 : 503, payload)
    rescue StandardError => error
      json_response(503, "status" => "error", "error" => "#{error.class}: #{error.message}")
    end

    def json_response(status, payload)
      body = JSON.generate(payload)
      [
        status,
        {
          "content-type" => "application/json; charset=utf-8",
          "content-length" => body.bytesize.to_s,
          "cache-control" => "no-store"
        },
        [body]
      ]
    end

    def error_page(error)
      "<h1>WorkingBro Web error</h1><p>#{h(error.class.name)}: #{h(error.message)}</p>"
    end

    def authenticated?(request)
      @authenticator && @authenticator.call(request.env)
    rescue StandardError
      false
    end

    def csrf_token(request)
      OpenSSL::HMAC.hexdigest("SHA256", @csrf_secret, request.script_name.to_s)
    end

    def valid_csrf_token?(request)
      submitted = request.params["authenticity_token"].to_s
      expected = csrf_token(request)
      submitted.bytesize == expected.bytesize && Rack::Utils.secure_compare(submitted, expected)
    end

    def action_form(request, path, label, style = nil)
      return "" unless @actions && authenticated?(request)

      <<~HTML
        <form class="action-form" method="post" action="#{h(request.script_name)}#{h(path)}">
          <input type="hidden" name="authenticity_token" value="#{h(csrf_token(request))}">
          <button class="action-button #{h(style)}" type="submit">#{h(label)}</button>
        </form>
      HTML
    end

    def job_actions(request, job)
      return "" unless @actions && authenticated?(request)

      jid = job.fetch("jid")
      state = job["state"]
      forms = []
      if %w[ready scheduled retry_wait reserved].include?(state)
        forms << action_form(request, "/jobs/#{jid}/cancel", state == "reserved" ? "Request cancellation" : "Cancel", "warning")
      end
      forms << action_form(request, "/jobs/#{jid}/retry", "Retry now", "success") if state == "dead"
      forms << action_form(request, "/jobs/#{jid}/delete", "Delete", "danger") unless state == "reserved"
      forms.empty? ? "" : %(<div class="actions">#{forms.join}</div>)
    end

    def queue_actions(request, queue)
      return "" unless @actions && authenticated?(request)

      if store.paused?(queue)
        %(<div class="actions">#{action_form(request, "/queues/#{path_escape(queue)}/unpause", "Unpause queue", "success")}</div>)
      else
        %(<div class="actions">#{action_form(request, "/queues/#{path_escape(queue)}/pause", "Pause queue", "warning")}</div>)
      end
    end

    def table(headers, rows)
      head = headers.map { |header| "<th>#{h(header)}</th>" }.join
      body = rows.map do |row|
        "<tr>#{row.map { |cell| "<td>#{cell}</td>" }.join}</tr>"
      end.join
      "<div class=\"panel-table\"><table><thead><tr>#{head}</tr></thead><tbody>#{body}</tbody></table></div>"
    end

    def pagination_for(request, total)
      total = Integer(total)
      total_pages = [(total.to_f / JOBS_PAGE_SIZE).ceil, 1].max
      requested_page = Integer(request.params["page"] || 1)
      page = [[requested_page, 1].max, total_pages].min
      {
        page:,
        total:,
        total_pages:,
        offset: (page - 1) * JOBS_PAGE_SIZE,
        first: total.zero? ? 0 : ((page - 1) * JOBS_PAGE_SIZE) + 1,
        last: [page * JOBS_PAGE_SIZE, total].min
      }
    rescue ArgumentError, TypeError
      pagination_for_page(total, 1)
    end

    def job_class_filter(request)
      value = request.params["job_class"].to_s
      value.empty? ? nil : value
    end

    def job_class_filter_form(request, selected)
      options = store.job_classes.map do |job_class|
        selected_attribute = job_class == selected ? ' selected="selected"' : ""
        %(<option value="#{h(job_class)}"#{selected_attribute}>#{h(job_class)}</option>)
      end.join
      clear = if selected
                %(<a class="filter-clear" href="#{h(request.script_name)}#{h(request.path_info)}">Clear</a>)
              else
                ""
              end

      <<~HTML
        <form class="job-filters" method="get" action="#{h(request.script_name)}#{h(request.path_info)}">
          <div class="filter-field">
            <label for="job-class-filter">Job class</label>
            <select id="job-class-filter" name="job_class">
              <option value="">All job classes</option>
              #{options}
            </select>
          </div>
          <button class="filter-button" type="submit">Filter</button>
          #{clear}
        </form>
      HTML
    end

    def pagination_for_page(total, page)
      total_pages = [(total.to_f / JOBS_PAGE_SIZE).ceil, 1].max
      page = [[page, 1].max, total_pages].min
      {
        page:,
        total:,
        total_pages:,
        offset: (page - 1) * JOBS_PAGE_SIZE,
        first: total.zero? ? 0 : ((page - 1) * JOBS_PAGE_SIZE) + 1,
        last: [page * JOBS_PAGE_SIZE, total].min
      }
    end

    def pagination_controls(request, pagination)
      page = pagination.fetch(:page)
      total_pages = pagination.fetch(:total_pages)
      pages = pagination_pages(page, total_pages)
      buttons = pages.map do |number|
        if number == :gap
          %(<span class="page-gap" aria-hidden="true">…</span>)
        elsif number == page
          %(<span class="page-current" aria-current="page">#{number}</span>)
        else
          pagination_link(number, number, request)
        end
      end.join

      <<~HTML
        <nav class="pagination" aria-label="Job list pagination">
          <span class="pagination-summary">Showing #{number(pagination.fetch(:first))}–#{number(pagination.fetch(:last))} of #{number(pagination.fetch(:total))} jobs</span>
          #{page > 1 ? pagination_link("Previous", page - 1, request) : %(<span class="page-disabled">Previous</span>)}
          #{buttons}
          #{page < total_pages ? pagination_link("Next", page + 1, request) : %(<span class="page-disabled">Next</span>)}
        </nav>
      HTML
    end

    def pagination_pages(page, total_pages)
      return (1..total_pages).to_a if total_pages <= 7

      pages = [1, total_pages, *(page - 2..page + 2)].select { |number| number.between?(1, total_pages) }.uniq.sort
      pages.each_cons(2).each_with_object([pages.first]) do |(left, right), result|
        result << :gap if right - left > 1
        result << right
      end
    end

    def pagination_link(label, page, request)
      params = request.params.merge("page" => page.to_s)
      query = Rack::Utils.build_query(params)
      href = "#{request.script_name}#{request.path_info}?#{query}"
      %(<a class="page-link" href="#{h(href)}">#{h(label)}</a>)
    end

    def link(label, request, path)
      %(<a href="#{h(request.script_name)}#{h(path)}">#{h(label)}</a>)
    end

    def badge(value, style = nil)
      value = value.to_s
      style ||= case value
                when "succeeded", "active", "ready", "recovered" then "success"
                when "failed", "dead", "poisoned" then "danger"
                when "retry_wait", "scheduled", "paused", "orphaned" then "warning"
                end
      %(<span class="badge #{h(style)}">#{h(value)}</span>)
    end

    def display_class(job)
      active_job_payload(job)&.fetch("job_class", nil) || job["class"]
    end

    def argument_summary(job)
      JSON.generate(display_arguments(job)).byteslice(0, 180)
    rescue JSON::GeneratorError
      "(invalid arguments)"
    end

    def display_arguments(job)
      payload = active_job_payload(job)
      arguments = payload&.key?("arguments") ? payload["arguments"] : parse_arguments(job)
      redact_arguments(arguments)
    end

    def redact_arguments(value)
      filtered = redact_argument_value(value)
      filter = store.configuration.argument_filter
      filter ? filter.call(filtered) : filtered
    rescue StandardError => error
      WorkingBro.logger.error("WorkingBro argument filter failed: #{error.class}: #{error.message}")
      "[FILTERED]"
    end

    def redact_argument_value(value)
      case value
      when Array
        value.map { |item| redact_argument_value(item) }
      when Hash
        value.each_with_object({}) do |(key, item), result|
          result[key] = sensitive_argument_key?(key) ? "[FILTERED]" : redact_argument_value(item)
        end
      else
        value
      end
    end

    def sensitive_argument_key?(key)
      store.configuration.sensitive_argument_keys.any? do |sensitive_key|
        key.to_s.casecmp?(sensitive_key.to_s)
      end
    end

    def active_job_payload(job)
      return unless job["class"] == "WorkingBro::ActiveJobWrapper"

      payload = parse_arguments(job).first
      payload if payload.is_a?(Hash)
    end

    def parse_arguments(job)
      value = job["args"]
      value.is_a?(String) ? JSON.parse(value) : value
    rescue JSON::ParserError
      []
    end

    def timestamp(value)
      return "" if value.nil? || value.to_s.empty?

      Time.at(Float(value)).utc.iso8601(3)
    rescue ArgumentError, TypeError
      value.to_s
    end

    def friendly_timestamp(value, now:)
      return "" if value.nil? || value.to_s.empty?

      time = Time.at(Float(value)).utc
      absolute = time.strftime("%b %e, %Y at %H:%M").gsub("  ", " ")
      %(<time class="job-time" datetime="#{h(time.iso8601)}"><span class="time-relative">#{h(relative_time(time, now))}</span><span class="time-absolute">#{h(absolute)}</span></time>)
    rescue ArgumentError, TypeError
      h(value)
    end

    def relative_time(time, now)
      seconds = Float(now) - time.to_f
      future = seconds.negative?
      distance = seconds.abs
      return future ? "in less than a minute" : "less than a minute ago" if distance < 60

      value, unit = if distance < 3_600
                      [(distance / 60).floor, "minute"]
                    elsif distance < 86_400
                      [(distance / 3_600).floor, "hour"]
                    elsif distance < 2_592_000
                      [(distance / 86_400).floor, "day"]
                    elsif distance < 31_536_000
                      [(distance / 2_592_000).floor, "month"]
                    else
                      [(distance / 31_536_000).floor, "year"]
                    end
      label = "#{number(value)} #{unit}#{value == 1 ? "" : "s"}"
      future ? "in #{label}" : "#{label} ago"
    end

    def path_escape(value)
      Rack::Utils.escape_path(value.to_s)
    end

    def number(value)
      value.to_i.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
    end

    def empty_state(message)
      %(<p class="empty">#{h(message)}</p>)
    end

    def navigation_count(path)
      case path
      when "/queues" then store.queue_names.sum { |queue| store.queue_size(queue) }
      when "/busy" then store.busy_jobs.length
      when "/scheduled" then store.redis.zcard(store.keys.scheduled)
      when "/retries" then store.redis.zcard(store.keys.retries)
      when "/dead" then store.redis.zcard(store.keys.dead)
      when "/processes" then store.redis.zcard(store.keys.processes)
      end
    end

    def navigation_icon(path)
      case path
      when "/"
        %(<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><rect x="1.5" y="1.5" width="5.5" height="5.5" rx="1.2"/><rect x="9" y="1.5" width="5.5" height="5.5" rx="1.2"/><rect x="1.5" y="9" width="5.5" height="5.5" rx="1.2"/><rect x="9" y="9" width="5.5" height="5.5" rx="1.2"/></svg>)
      when "/busy", "/processes"
        %(<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><rect x="1.5" y="2" width="13" height="4" rx="1.2"/><rect x="1.5" y="9" width="13" height="4" rx="1.2"/><circle cx="11.5" cy="4" r=".7" fill="currentColor"/><circle cx="11.5" cy="11" r=".7" fill="currentColor"/></svg>)
      when "/queues"
        %(<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><ellipse cx="8" cy="4.5" rx="5.5" ry="2"/><path d="M2.5 4.5v3c0 1.1 2.46 2 5.5 2s5.5-.9 5.5-2v-3"/><path d="M2.5 7.5v3c0 1.1 2.46 2 5.5 2s5.5-.9 5.5-2v-3"/></svg>)
      when "/retries"
        %(<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><path d="M8 1.5c3.5 0 6 2.8 5.8 5.8C13.5 10.6 11 13 8.3 13.4a5.9 5.9 0 0 1-4.2-1"/><polyline points="8,1.5 8,5.5 10.5,5.5"/></svg>)
      when "/scheduled"
        %(<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><circle cx="8" cy="8" r="5.75"/><path d="M8 5v3l2.2 2"/></svg>)
      when "/dead"
        %(<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><path d="M6.54 2.25 1.25 11.5A1.65 1.65 0 0 0 2.7 14h10.6a1.65 1.65 0 0 0 1.45-2.5L9.46 2.25a1.65 1.65 0 0 0-2.92 0z"/><path d="M8 6.5v3"/><circle cx="8" cy="11.3" r=".6" fill="currentColor"/></svg>)
      when "/metrics"
        %(<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><path d="M2 13.5h12"/><path d="M3.5 11V7.5h2V11zM7 11V3h2v8zM10.5 11V5.5h2V11z"/></svg>)
      else
        %(<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><path d="M3 2.5h10v11H3z"/><path d="M5 5h6M5 8h6M5 11h4"/></svg>)
      end
    end

    def h(value)
      Rack::Utils.escape_html(value.to_s)
    end

    class NotFound < StandardError; end
  end
end
