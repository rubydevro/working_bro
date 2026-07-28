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
- fenced coordinator leader election;
- automatic active-job uniqueness and an optional transactional SQL outbox;
- cooperative cancellation and protected operational actions;
- client/server middleware and lifecycle callbacks;
- queue pause/unpause;
- a threaded worker CLI;
- a web console for queue and job inspection.

It does not yet provide batches, a long-term history projector, cron, Redis
Cluster support, or production compatibility guarantees.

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
  config.crash_window = 24.hours.to_i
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

Jobs are automatically unique while active. If the same application job class
and canonical arguments are already ready, scheduled, running, or waiting to
retry, another enqueue returns the existing job ID and does not add another
queue entry:

```ruby
first = ReportJob.perform_async(42)
second = ReportJob.perform_async(42)
first == second # true while the first job is active
```

The queue and scheduling options are not part of the identity: `ReportJob(42)`
is one active logical job even if a second caller requests another queue. After
success, cancellation, expiry, permanent failure, or poison quarantine, the
same class and arguments may be enqueued as a new job.

This enqueue uniqueness does not prevent at-least-once redelivery after a
worker dies. External side effects must still be idempotent.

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

For Active Job, uniqueness uses the underlying application class and its
serialized application arguments. Wrapper metadata such as Active Job's own
job ID is excluded. A duplicate Active Job receives the existing WorkingBro
provider job ID.

## Transactional Active Record outbox

The optional outbox commits the enqueue intent in the same database transaction
as application data, then a WorkingBro worker publishes it to Redis:

```console
bin/rails generate working_bro:install
bin/rails db:migrate
```

```ruby
WorkingBro.configure do |config|
  config.outbox_enabled = true
end
```

With the outbox enabled, `perform_async` inserts an outbox row. A rollback
removes that row; a commit makes it available to the worker-side dispatcher.
Publishing is retried with backoff, stale dispatcher locks are recoverable, and
same-JID replay plus active-job uniqueness make an ambiguous publish safe to
retry.

Applications that generated the outbox migration with `0.1.0.pre14` must add
the uniqueness column:

```console
bin/rails generate working_bro:outbox_uniqueness
bin/rails db:migrate
```

At least one WorkingBro worker must be running to drain the outbox. This
prerelease has automated SQLite coverage; validate the migration, locking
behavior, and failover path against your production database before relying on
it for critical work.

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
- per-minute enqueue, success, and failed-attempt counters by queue;
- a live Chart.js throughput chart refreshed every five seconds.

Write actions are disabled by default. Place the mount behind your application's
administrator authentication even when it is read-only:

```ruby
authenticate :user, ->(user) { user.admin? } do
  mount WorkingBro::Web => "/working_bro"
end
```

To enable cancel, retry, delete, pause, and unpause, pass an authenticator that
checks the Rack request environment. WorkingBro refuses to enable actions
without one and protects its forms with per-instance CSRF tokens:

```ruby
console = WorkingBro::Web.new(
  actions: true,
  authenticator: ->(env) { env.fetch("warden").user&.admin? }
)

authenticate :user, ->(user) { user.admin? } do
  mount console => "/working_bro"
end
```

Sensitive argument keys such as `password`, `token`, `secret`, and `api_key`
are recursively redacted in the console. Add keys or replace the filter:

```ruby
WorkingBro.configure do |config|
  config.sensitive_argument_keys << "private_note"
  config.argument_filter = ->(arguments) { MyArgumentFilter.call(arguments) }
end
```

## Reliability model

WorkingBro uses Redis keys prefixed with `wb:{wb}:` by default. Reserving a job
atomically moves its ID from a public queue into a private per-process in-flight
list and creates a tokenized attempt record. A dedicated heartbeat thread marks
the process alive.

Workers compete for a renewable coordinator lease. Only its current fenced
owner can promote due jobs or recover processes. When a process has missed
heartbeats beyond `dead_after`, the coordinator atomically returns its in-flight
jobs to their original queues. Crash timestamps are kept in a rolling window,
24 hours by default. After `max_crashes` orphan recoveries inside that window,
the job is put in the dead set as a poison job instead of repeatedly killing
workers. Older crashes age out of the decision:

```ruby
WorkingBro.configure do |config|
  config.max_crashes = 3
  config.crash_window = 24.hours.to_i
end
```

`crash_count` is the count in the active window as of the latest recovery;
`total_crash_count` is retained for diagnostics.

## Production-pilot controls

Choose uniqueness per job:

```ruby
class RefreshCacheJob
  include WorkingBro::Job
  job_options unique: :until_finished # default
end

class AuditEventJob
  include WorkingBro::Job
  job_options unique: false
end

class RebuildIndexJob
  include WorkingBro::Job
  job_options unique: :until_executing, unique_for: 2.hours
end
```

Configure retry behavior:

```ruby
class ApiDeliveryJob
  include WorkingBro::Job
  job_options retry: 12, retry_for: 24.hours, backtrace: 10
  discard_on JSON::ParserError, ArgumentError
  retry_delay { |attempt, error| error.respond_to?(:retry_after) ? error.retry_after : attempt**4 + 15 }
  retries_exhausted { |reservation, error| ErrorTracker.notify(error, jid: reservation.jid) }
end
```

Bound deployment shutdown and publish deployment metadata:

```ruby
WorkingBro.configure do |config|
  config.shutdown_timeout = 25
  config.release_id = ENV["RENDER_GIT_COMMIT"]
  config.environment = Rails.env
  config.process_metadata = { "region" => ENV["REGION"] }
end
```

When the shutdown deadline expires, processor threads stop and their Redis
reservations remain owned by the process record. The coordinator recovers them
after the heartbeat crosses `dead_after`.

Health endpoints are JSON and do not expose job arguments:

```text
GET /working_bro/health/live
GET /working_bro/health/ready
GET /working_bro/health
```

Readiness checks Redis, stale workers, Redis invariants, and—when enabled—the
outbox database and oldest pending row. Configure the outbox threshold with
`config.health_outbox_max_age`.

Inspect invariants directly without modifying Redis:

```ruby
WorkingBro.store.check_invariants(limit: 1_000)
```

Job and attempt records expose `queue_latency`, `execution_duration`,
`retry_wait_duration`, and `outbox_latency`. Per-minute metrics include
aggregate `execution_seconds` and `queue_latency_seconds`.

Run the real PostgreSQL outbox concurrency test with a dedicated test database:

```console
WORKING_BRO_POSTGRES_TEST_URL=postgresql://localhost/working_bro_test \
  bundle exec ruby -Itest test/postgres_outbox_test.rb
```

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
WorkingBro.store.cancel(jid)
WorkingBro.store.retry_dead(jid)
WorkingBro.store.delete_job(jid)
WorkingBro.store.promote_due
WorkingBro.store.reap_dead_processes
WorkingBro.store.minute_metrics(minutes: 60)
```

Running jobs are cancelled cooperatively. Long-running code should periodically
call `WorkingBro.check_cancelled!` (or inspect `WorkingBro.cancelled?`) at safe
interruption points. A process cannot be forcibly killed without also
interrupting its other threads; process death is instead handled by orphan
recovery.

## Middleware and lifecycle callbacks

```ruby
WorkingBro.configure do |config|
  config.client_middleware.add(MyClientMiddleware)
  config.server_middleware.add(MyServerMiddleware)

  config.on_startup { |payload| Rails.logger.info(payload) }
  config.on_error { |payload| ErrorTracker.capture(payload.fetch(:error)) }
  config.on_death { |payload| Alerting.poison_job(payload.fetch(:jid)) }
  config.on_recovery { |payload| Rails.logger.warn(payload) }
  config.on_shutdown { |payload| Rails.logger.info(payload) }
end
```

Middleware uses `call(context) { |arguments| ... }` and may pass transformed
arguments to the inner block. Callback failures are logged and isolated from
job execution and worker lifecycle.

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

## License

WorkingBro is available under the MIT License.

Copyright (c) 2026 Ruby Dev SRL.
