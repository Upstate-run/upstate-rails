# Changelog

## 0.15.0

- Upstate now shows whether a failed Active Job succeeded on a later attempt or gave up.
- Job errors now include the job's id. Job arguments are still never sent.

## 0.14.1

- A console, `rails runner`, Rake task or short command that reports an error no longer counts as part of your app.

## 0.14.0

- Each process now tells Upstate its type, your app version and when it started, with the settings check it already makes, so Upstate can confirm a deploy even while a process is idle. Set `UPSTATE_ROLE` to name your own workers.
- A process is named to Upstate only once it has run for a minute, and never from a console, `rails runner` or a Rake task, so a short command no longer counts as part of your app.

## 0.13.0

- Apps that do not run behind kamal-proxy now send request counts, server errors and response times per route pattern, shown in Upstate as reported by the app. Needs Error reporting on. Switch it off with `config.upstate.requests = false` or `UPSTATE_REQUESTS=0`.

## 0.12.13

- Upstate is told which process is reporting (web, job), so an app without containers counts one component for each. Set `UPSTATE_ROLE` to use your own names.

## 0.12.12

- Errors from the first seconds after boot are no longer lost. A small number are held in memory until Upstate answers whether error reporting is on, then sent, or thrown away if it is off or unknown after 30 seconds. A process that exits during that time asks once before it goes, within the two seconds it already spends sending.

## 0.12.11

- Repeated queries (N+1) now say where they run: the first line of your own code, as a path relative to your app and a line number.

## 0.12.10

- A request with `?upstate_follow=<code>` is traced like one with the `x-upstate-trace` header, so a link can follow one request.

## 0.12.9

- Request steps carry the response status, and a randomly sampled request that ends in a 404 is no longer traced.

## 0.12.8

- The app version is read from `UPSTATE_REVISION`, `APP_VERSION`, `KAMAL_VERSION` or `REVISION` (first one set), so apps on Hatchbox and other hosts report a release.

## 0.12.7

- Errors from different endpoints are no longer merged.

## 0.12.6

- New option to show more query text in traces.

## 0.12.5

- Database query text now shows in traces for more queries.

## 0.12.4

- Database query text now shows in traces for more queries.

## 0.12.3

- Database query text now shows in traces for more queries.

## 0.12.2

- Database query text now shows in traces for more apps.

## 0.12.1

- A traced request now keeps up to 1,000 steps in each app, up from 50.

## 0.12.0

- Follow a request across a database inbox or custom queue with `Upstate::Rails.trace_context` and `Upstate::Rails.continue_trace`.

## 0.11.1

- Slow-request samples carry the request ID, so Upstate can open the full request from a sample.

## 0.11.0

- Follow a request across your apps and jobs by its request ID. Force a trace from code (`upstate_trace` in a controller or job, `Upstate::Rails.force_trace!`) or with a token. Set `config.upstate.trace_propagate_hosts` to the hosts of your own services that should receive the request ID.

## 0.10.1

- A report retried after performance detail was switched off keeps its place, so it can't be counted twice.

## 0.10.0

- Add performance detail for Signals, set per environment in Upstate. Upstate returns the environment's sampling level (`performance`: off, slowest, above_p95 or all) from the same background check as error reporting (`GET /ingest/v1/app-reports/settings`). While the level is off, which is the default and what a server that predates it answers, the app collects and sends nothing, and the query, template and request subscribers are not installed. It also stays off while Error reporting is off for the environment.
- With a level on, the app reports per minute, per `Controller#action` and per job class, where the time went: database, views, outbound HTTP and total milliseconds, next to the counts and timing histogram it already sends. They travel in a new `performance` section of the same `POST /ingest/v1/app-reports` batches, with the same `batch_id` retry rules.
- The slowest request per endpoint per minute can be kept as a sample: its duration, status and up to 8 spans (the longest queries, templates and outbound HTTP calls) with offset, duration and nesting, at most 16 KB. Query text is sent as its shape only: every string, number and bind value is removed, then the existing scrubber runs over it. Templates are named relative to `app/views`. Outbound HTTP is the method and host name only (an IP address is sent as `[ip]`). Which requests become samples follows the level: the slowest few each hour, requests slower than the endpoint's p95, or the slowest of every endpoint every minute (up to three per endpoint in the first 15 minutes after boot).
- N+1 hints are worked out in the app: a query shape that one request ran five or more times with different bind values is reported as a fingerprint, the query shape (no values), a repeat count, the number of distinct binds and the total milliseconds. The bind values are never sent.
- Sending follows the error reporter's rules: it never blocks or raises into a request or job, backs off on 429 and 503, stops on 401, and `UPSTATE_ERRORS=0` (or `config.upstate.errors = false`) keeps performance detail off as well. An app that forces errors on (`UPSTATE_ERRORS=1`) now also asks Upstate for the sampling level, and only for that.
- The health endpoint and its response are unchanged.

## 0.9.1

- Error reports need one switch, in Upstate. Upgrade, set `UPSTATE_HEALTH_TOKEN`, and turn on **Error reporting** for the environment in Upstate. Within about five minutes the app starts sending; no app setting is needed. Your app captures, queues and sends nothing while Error reporting is off in Upstate.
- When `config.upstate.errors` and `UPSTATE_ERRORS` are unset (auto), the app asks `GET /ingest/v1/app-reports/settings` with the health token, from a background thread after boot and then about every five minutes (plus or minus 10%), and never blocks boot, a request or a job. A failed check keeps the last answer and retries; a 401, 403 or 404 (for example from an older Upstate) leaves reporting off and asks again after 15 minutes. A report answered 403 `reporting_disabled` stops capture until the next check. Turning Error reporting off in Upstate discards anything still queued.
- `UPSTATE_ERRORS=0` or `config.upstate.errors = false` keeps it off: nothing is captured and the app never asks. `UPSTATE_ERRORS=1` or `config.upstate.errors = true` still forces it on without asking, as in 0.9.0.
- `bin/rails upstate:verify` shows the app switch (auto, on or off) in the `error reporting` check. In auto it says the app asks Upstate. It sends and asks nothing.
- Fix the slowest-actions error count: an action counts as an error only when its final status is 5xx. An exception Rails maps to a 4xx response (for example `ActiveRecord::RecordNotFound` becoming a 404) is no longer counted, so the Health tab no longer shows a server error that kamal-proxy never saw. A raised `RuntimeError` or a 503 still counts.

## 0.9.0

- Add opt-in error reports. Off by default: nothing is sent until `UPSTATE_ERRORS=1` (or `config.upstate.errors = true`) is on for the environment in Upstate (Error reporting) and set in the app. Unhandled errors from requests and jobs (Rails.error subscriber, a Rack middleware and ActiveJob notifications) are scrubbed in the process (Rails `filter_parameters` plus credential-shaped patterns), queued in a bounded in-memory queue and pushed from a background thread to `/ingest/v1/app-reports` as gzip JSON, authenticated with `UPSTATE_HEALTH_TOKEN`. It never blocks or raises into the app, backs off on 429 and 503, and stops on 401 and 403 as Upstate instructs. Worker roles also push their per-minute `job_runs`. New settings: `config.upstate.errors`, `url`, `role`, `filter_parameters`, `ignore_exceptions` (and `UPSTATE_ERRORS`, `UPSTATE_URL`, `UPSTATE_ROLE`).
- Identical errors waiting to be sent (same class, scrubbed message and top in-app frames, within the same hour) are folded into one item with `errors[].count` instead of one item each. Over the 200-per-minute cap a repeat of an error already waiting still raises its count; only a new error over the cap is counted in `dropped.errors`.
- Job names are cut to Upstate's rules (1 to 200 characters of letters, digits, `_`, `:`, `#`, `/`, `.` and `-`, no spaces) before they are sent, in `job_runs` and in an error's `worker`: other characters become `_`, names that collapse together are merged, and a job with no usable name is skipped, so a batch is never refused for a job name.
- `rake upstate:verify` reports whether error reports are on in this process. It sends nothing.
- The health endpoint and its response are unchanged.
- Every error report carries a `batch_id` (a UUID). A retry after a 503, a 429 or a network error resends the same body under the same id, so a request whose 202 was lost is not counted or billed twice; nothing newer is sent until it is delivered. A batch split to fit the size limit gives each half its own id.
- Fix the scrubber redacting only the first word of a sensitive value inside escaped JSON (for example `{\"password\":\"a b c\"}` inside a message): the whole value is now redacted in escaped and plain JSON, including values with spaces and escaped quotes.

## 0.8.0

- Report job runs: a new `job_runs` section with the same per-minute shape as `actions`, built from ActiveJob's `perform.active_job` notification. Each minute lists, per job class, the runs finished (`count`), how many raised (`errors`) and run-time `duration_buckets`. Upstate attributes the runs to the version of the container that executed them, so a deploy can be compared job by job. Class names only: never arguments, queue names, job ids or exception details. It covers ActiveJob jobs run in the same container that serves `/upstate/health` (for example Solid Queue inside Puma, or GoodJob in async mode); a native Sidekiq worker emits no ActiveJob event and a job-only container that nothing reads is not reported. Kept in per-process files like `actions` (`jobs-<pid>.json` in the same temporary directory), at most 200 class names per minute.
- Report the top 25 actions per minute (was 10), and for both `actions` and `job_runs` a `dropped` count per minute: how many further names the cut left out (a lower bound when several processes serve). Servers that predate this keep the first 10 actions per minute and ignore the new fields. Each of `actions` and `job_runs` is also kept to 32 KB of JSON, dropping the oldest minutes first, so a host with several containers stays inside the observer's 256 KiB observation limit.

## 0.7.0

- Report the reporter's name and version, and this process's resident memory (`rss_bytes`, Linux only, otherwise `null`) and Ruby GC counters (`process.gc`). Counts and sizes only. They describe the one Puma worker that answered the request; workers are not merged.
- Add `queues` (name, depth, oldest queued age; top 50), `served_queues` (queues served by live workers) and `classes` (per job class processed, failed and run time over 5 minutes; top 50) to `jobs` for Solid Queue, GoodJob and Sidekiq where the adapter exposes them. Each is `null` independently if it cannot be read. Arguments, errors and job ids are never read.

## 0.6.0

- Report the oldest active Solid Queue claim independently of recent run history, so fast jobs can be checked for stuck runs. Report the latest successful completion even when newer failures fill the history sample.
- Allow applications to report aggregate progress for a durable inbox or outbox through the authenticated health endpoint.

## 0.5.0

- With no `UPSTATE_HEALTH_TOKEN` in a development or test environment, `rake upstate:verify` reports a `note` instead of `FAIL`, says this is expected outside production, prints the production command and exits 0. Without a token in production it still fails.
- Document running the check in production: `kamal app exec --reuse 'bin/rails upstate:verify'`.

## 0.4.0

- Add `rake upstate:verify`, a read-only check that sends nothing to Upstate and writes nothing (it reads the app's database, as the endpoint does, and does not touch the cache, job systems, recurring-job tables or action rollups): disabled or configured, token presence (never the value), reporter and runtime versions, and endpoint authorization and response. Nothing runs on install, and it sends nothing to Upstate.

## 0.3.0

- Solid Queue: report the app's recurring jobs in a new `recurring` section so Upstate can
  propose a check-in for each one:
  - `tasks`: `{key, class_name, schedule, interval_seconds}` for each entry of
    `config/recurring.yml` (or `SOLID_QUEUE_RECURRING_SCHEDULE`) under the current Rails
    environment key. `interval_seconds` is the longest gap between the next runs, from Fugit
    when it is loaded. Job arguments, `command:` and queue names are never read.
  - `runs`: for those jobs, the last 24 hours (newest 10 finished runs per job, plus every run still going at any age; running jobs are read independently of the row limits; finished and failed runs are the newest by end time) as `{key, run_id,
    started_at, finished_at, result}` with `result` of `success`, `fail` or `running`,
    read from Solid Queue's own tables so any container reports them. `run_id` is
    `sq-<job id>`. Solid Queue keeps no start time once a job finishes, so `started_at` is
    only present while a run is going.
  - The section is left out when there is no readable schedule or another job adapter is
    in use (sidekiq-cron and GoodJob cron are not read yet; `Upstate::Rails::Recurring::SOURCES`
    is the seam). The schema stays 1 and the section is additive: servers that predate it
    ignore it, and this gem keeps working against them.

## 0.2.0

- Report database health in the `database` section, for the primary connection on
  PostgreSQL:
  - `size_bytes`: `pg_database_size(current_database())` (this database only, not WAL or
    other databases on the server);
  - `connections`: `{in_use, max}` (client connections and `max_connections`);
  - `oldest_transaction_age_seconds` (0 when none is open) and `idle_in_transaction`, for
    sessions the app's role can see;
  - `xid_age`: `age(datfrozenxid)` (transaction ID wraparound headroom used);
  - `replication`: replica replay lag, or the replica count and largest `replay_lag` on a
    primary where visible; left out otherwise;
  - `largest_tables`: the 5 largest tables with total size and estimated live/dead rows.
    Table names and numbers only, never row data.
- One transaction with a 250ms `SET LOCAL statement_timeout` and a savepoint per query.
  Anything that fails, or another adapter, is left out; it never changes `database.ok` or
  the status. The schema stays 1 (all fields are additive); Upstate servers that predate
  them ignore them.

## 0.1.0

- First release: `GET /upstate/health` (schema 1) with boot facts, migrations, DB pool, Puma,
  Solid Queue / Sidekiq / GoodJob job numbers, cache probe, and per-minute action rollups.
