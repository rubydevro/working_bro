# Changelog

## 0.1.0.pre17

- Set the gem author and copyright holder to Ruby Dev SRL.
- Add RubyGems source, changelog, and MFA metadata.

## 0.1.0.pre16

- Add per-job uniqueness modes (`false`, `until_executing`, and
  `until_finished`) plus optional uniqueness lock TTLs.
- Add a real PostgreSQL `FOR UPDATE SKIP LOCKED` concurrent-dispatcher
  integration test, while retaining SQLite coverage.
- Add configurable bounded worker shutdown that leaves unfinished reservations
  available for orphan recovery.
- Add JSON live/readiness/combined health endpoints with Redis, outbox,
  stale-process, and invariant checks.
- Add a bounded read-only Redis invariant inspector for state indexes, queue
  entries, reservations, and uniqueness locks.
- Add retry windows, custom delay callbacks, non-retryable exceptions,
  configurable backtraces, exhaustion reasons, and isolated exhaustion hooks.
- Track queue latency, execution duration, retry-wait duration, and SQL outbox
  dispatch latency.
- Publish worker status, gem version, release, environment, queues, and custom
  deployment metadata in the process registry and web console.

## 0.1.0.pre15

- Make active jobs automatically unique by application job class and canonical
  arguments, without requiring caller-supplied idempotency keys.
- Hold uniqueness across ready, scheduled, reserved, and retry-wait states and
  atomically release it on success, cancellation, expiry, death, or poison
  quarantine.
- Apply the same uniqueness identity to native jobs, Active Job application
  arguments, concurrent Redis enqueues, and pending SQL outbox entries.
- Replace lifetime poison counts with an exact configurable rolling crash
  window that defaults to 24 hours, while retaining a diagnostic lifetime
  crash total.
- Add an outbox uniqueness upgrade migration generator for applications that
  installed the prerelease outbox before `pre15`.

## 0.1.0.pre14

- Add stable enqueue idempotency keys with payload-conflict detection and make
  Active Job use its job ID as the WorkingBro provider ID.
- Add an opt-in transactional Active Record outbox, migration generator,
  lock recovery, retry backoff, and a worker-side dispatcher.
- Elect one coordinator with a renewable, fenced Redis lease so stale
  coordinators cannot promote or recover jobs.
- Enforce expiry immediately before ready jobs execute.
- Add cooperative cancellation, dead-job retry, and safe deletion APIs.
- Add explicitly enabled, authenticated, CSRF-protected web actions for
  cancel, retry, delete, pause, and unpause.
- Add ordered client and server middleware plus isolated startup, shutdown,
  error, death, and recovery callbacks.
- Redact sensitive argument keys recursively in the web console and support a
  custom argument filter without modifying execution payloads.

## 0.1.0.pre13

- Replace the server-rendered metrics SVG with vendored Chart.js 4.5.1 and a
  responsive client-rendered canvas chart.
- Add a no-store JSON metrics endpoint with validated time windows, aligned
  series, aggregate totals, and Rails mount-prefix support.
- Refresh the chart and metric cards every five seconds, pause polling while
  the page is hidden, prevent overlapping requests, and surface update errors.
- Serve pinned Chart.js and WorkingBro chart assets directly from the Rack
  application with immutable asset caching.

## 0.1.0.pre12

- Register every application job class in Redis when it is first enqueued,
  including the underlying class for Active Job wrapper entries.
- Maintain atomic per-class indexes across ready, busy, scheduled, retry, dead,
  successful, promoted, and orphan-recovery transitions.
- Add a job-class dropdown with accurate filtered counts and pagination to all
  job collection pages.

## 0.1.0.pre11

- Show only the application job arguments for Active Job wrapper entries in
  job tables and detail pages.
- Record Chart.js as the planned client-side chart library for metrics and the
  future live dashboard.

## 0.1.0.pre10

- Format job creation times as a readable relative age with a secondary
  absolute date, without milliseconds or a displayed timezone.

## 0.1.0.pre9

- Add dependency-free page-based navigation to queue, busy, scheduled, retry,
  and dead job tables.
- Fetch queued and sorted-set jobs by page with 25 jobs per page, clamp invalid
  page values safely, preserve query parameters, and honor Rails mount prefixes.

## 0.1.0.pre8

- Add a dependency-free SVG throughput chart to the metrics page with
  enqueued, succeeded, and failed-attempt series over the latest 60 minutes.
- Add aggregate 60-minute metric cards, chart axes, grid lines, legend, and
  responsive horizontal scrolling.

## 0.1.0.pre7

- Apply the supplied Working Bro operations-dashboard design to every web
  console page with a dark violet theme, top status bar, navigation cards,
  statistic tiles, dense data panels, responsive layout, and state badges.
- Keep the console server-rendered and dependency-free instead of shipping the
  mock React application from the design reference.
- Ignore the local `design/` source directory.

## 0.1.0.pre6

- Add atomic Redis per-minute counters for jobs enqueued per queue.
- Add atomic per-minute counters for finished successful and failed execution
  attempts per queue.
- Add configurable metric retention, a metrics query API, and a web metrics
  page showing the latest 60 minutes.
- Add `docs/STATUS.md` with the current readiness audit and prioritized roadmap.

## 0.1.0.pre5

- Add a read-only Rack/Rails web console with overview, queues, busy jobs,
  scheduled jobs, retries, dead jobs, processes, lifecycle events, and job
  detail pages.
- Retain an ordered attempt index for newly reserved jobs.

## 0.1.0.pre4

- Keep standalone worker lifecycle logs on stdout by default.
- Handle `INT`, `TERM`, and `TSTP` through the CLI main loop instead of doing
  threaded shutdown work from inside Ruby's signal trap.

## 0.1.0.pre3

- Load the WorkingBro Active Job adapter after the standalone CLI boots the
  Rails environment. This handles the executable loading WorkingBro before
  Rails and its Railtie exist.

## 0.1.0.pre2

- Load `WorkingBro::ActiveJobWrapper` in every worker process, independently of
  whether the Active Job adapter was loaded there.

## 0.1.0.pre1

- Initial proof of concept.
