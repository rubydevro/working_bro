# WorkingBro

WorkingBro is a Rails-first Redis background job runner built around one rule:
the process executing a job must not be the only process capable of recovering
it.

This repository currently contains an early POC. It provides:

- a Sidekiq-like Ruby job DSL;
- an Active Job adapter;
- JSON job arguments;
- named and weighted queues;
- scheduled jobs and automatic retries;
- atomic ready-to-in-flight reservation;
- process heartbeats and orphan recovery;
- durable crash counts and poison-job quarantine;
- reservation tokens that reject stale ACKs;
- queue pause/unpause;
- a threaded worker CLI.
- a read-only web console for queue and job inspection.

It does not yet provide batches, a SQL outbox, a long-term history projector,
middleware API, uniqueness, cron, Redis Cluster support, or production
compatibility guarantees.

## Install from a Rails application

Until the gem is published, reference this checkout:

```ruby
# Gemfile
gem "working_bro", path: "/absolute/path/to/working_bro"
```

Then run:

```console
bundle install
```

Create `config/initializers/working_bro.rb`:

```ruby
WorkingBro.configure do |config|
  config.redis_url = ENV.fetch("WORKING_BRO_REDIS_URL", "redis://127.0.0.1:6379/0")
  config.namespace = "wb"
  config.queues = [["critical", 3], ["default", 2], ["bulk", 1]]
  config.concurrency = Integer(ENV.fetch("WORKING_BRO_CONCURRENCY", 5))
  config.heartbeat_interval = 5
  config.dead_after = 30
  config.max_crashes = 3
  config.metrics_retention = 7.days.to_i
end
```

Start a worker:

```console
bundle exec working_bro -r ./config/environment
```

CLI flags override initializer settings:

```console
bundle exec working_bro -r ./config/environment -q critical,3 -q default,2 -c 10
```

## Native jobs

```ruby
class ReportJob
  include WorkingBro::Job

  job_options queue: "default", retry: 10

  def perform(report_id)
    Report.find(report_id).generate!
  end
end

ReportJob.perform_async(report.id)
ReportJob.perform_in(30, report.id)
ReportJob.set(queue: "critical", retry: 3).perform_async(report.id)
```

Arguments must round-trip through JSON. Pass record IDs instead of Active Record
instances.

## Active Job

Configure Rails:

```ruby
config.active_job.queue_adapter = :working_bro
```

Then use normal Active Job classes:

```ruby
class DeliverReportJob < ApplicationJob
  queue_as :default

  def perform(report)
    ReportMailer.finished(report).deliver_now
  end
end
```

## Web console

Mount the read-only console in `config/routes.rb`:

```ruby
require "working_bro/web"

Rails.application.routes.draw do
  mount WorkingBro::Web => "/working_bro"
end
```

Start Rails and visit
[`http://localhost:3000/working_bro`](http://localhost:3000/working_bro).

The console includes:

- overview and queue depths;
- paginated queued and currently running jobs;
- paginated scheduled, retry, and dead jobs;
- Redis-backed job-class filtering across every job table;
- worker processes and heartbeat age;
- lifecycle events;
- job arguments, metadata, attempts, and event history.
- per-minute enqueue, success, and failed-attempt counters by queue.

The POC console does not implement authentication. Only expose it locally, or
place the mount behind your application's existing administrator
authentication:

```ruby
authenticate :user, ->(user) { user.admin? } do
  mount WorkingBro::Web => "/working_bro"
end
```

## Reliability model

WorkingBro uses Redis keys prefixed with `wb:{wb}:` by default. Reserving a job
atomically moves its ID from a public queue into a private per-process in-flight
list and creates a tokenized attempt record. A dedicated heartbeat thread marks
the process alive.

Every worker also runs a small coordinator loop by default. When a process has
missed heartbeats beyond `dead_after`, a coordinator atomically returns its
in-flight jobs to their original queues. After `max_crashes` orphan recoveries,
the job is put in the dead set as a poison job instead of repeatedly killing
workers.

Successful execution and queue acknowledgement are separate moments. If the
job performs its side effect and the process dies before ACK, the job will run
again. WorkingBro is therefore **at least once**, not exactly once. Jobs with
external side effects must be idempotent.

## Redis requirements

The POC targets Redis 7.x through the `redis` Ruby gem. Use a dedicated Redis
database or instance with:

```text
maxmemory-policy noeviction
```

Choose AOF/RDB persistence and replication based on the amount of acknowledged
enqueue loss your application can tolerate. Worker recovery cannot compensate
for Redis itself losing data.

The current Lua scripts deliberately rely on cross-key atomicity and support a
single Redis primary. Redis Cluster is not supported.

## Operational API

```ruby
WorkingBro.store.job(jid)
WorkingBro.store.queue_size("default")
WorkingBro.store.pause("bulk")
WorkingBro.store.unpause("bulk")
WorkingBro.store.paused?("bulk")
WorkingBro.store.promote_due
WorkingBro.store.reap_dead_processes
WorkingBro.store.minute_metrics(minutes: 60)
```

## Metrics

WorkingBro records minute-bucketed counters in Redis as part of the same atomic
Lua transitions used to enqueue and finish jobs:

- `enqueued` per queue;
- `success` per queue;
- `failure` per queue.

`failure` counts each execution attempt that raises, including an attempt that
will be retried. `success` counts the final successful execution attempt.
Retries and orphan recovery do not count as new enqueues.

Metrics are retained for seven days by default:

```ruby
WorkingBro.configure do |config|
  config.metrics_retention = 14.days.to_i
end
```

Query recent non-empty minute buckets:

```ruby
WorkingBro.store.minute_metrics(minutes: 60)
```

The web console displays aggregate summary cards, a throughput chart, and the
per-queue minute table for the last 60 minutes at `/working_bro/metrics`.

Lifecycle events are kept in the bounded `wb:{wb}:events` Redis Stream for POC
inspection. Long-term SQL projection is planned but not implemented.

## Development

The test suite starts its own disposable Redis server:

```console
bundle exec rake test
gem build working_bro.gemspec
```

The broader product plan is in
[`docs/BUILD_PLAN.md`](docs/BUILD_PLAN.md).
