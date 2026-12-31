# upstate-rails

Rails app health for [Upstate](https://upstate.cloud): boot facts, migrations, database health, Puma, jobs, and the slowest actions. Counts only. Grouped error reports are available, and off until you turn them on in Upstate (see [Error reports](#error-reports-off-by-default)).

The gem adds one endpoint, `GET /upstate/health`. Upstate's host observer reads it from inside your server, over your private Docker network, every minute. By default nothing is sent anywhere by the gem itself.

## What is sent

- App version (the first set of `UPSTATE_REVISION`, `APP_VERSION`, `KAMAL_VERSION`, `REVISION`, else `unknown`), Rails and Ruby versions, whether YJIT is on, when the process booted.
- Whether the database answers, and whether migrations are pending.
- Database health for the primary connection (PostgreSQL only): its size in bytes (`pg_database_size`, this database only, not WAL or other databases), connections in use and `max_connections`, the oldest open transaction's age and the number of sessions idle in transaction (as visible to the app's role), `age(datfrozenxid)` (wraparound headroom), replication lag where this connection can see it, and the 5 largest tables with their total size and estimated live and dead rows. Table names are sent; row data never is. One transaction with a 250ms statement timeout and a savepoint per query; anything that fails, or MySQL/SQLite, is left out.
- Active Record pool size, busy and waiting connections.
- Puma workers, threads, backlog and spare capacity.
- The reporter's name and version, and, for the process that answered the request, resident memory in bytes (`process.rss_bytes`, read from `/proc/self/status` on Linux, `null` elsewhere) and Ruby GC counters (`process.gc`: `count`, `major_count`, `minor_count`, `heap_live_slots`, `total_allocated_objects`). Numbers only.
- Job numbers for Solid Queue, Sidekiq or GoodJob: queue depth, oldest queued age, worker count, jobs processed and failed in the last 5 minutes, and when something last ran.
- Per queue (top 50 by depth): the queue name, jobs ready to run and the oldest one's age. The queues your live workers serve (names, with `*` wildcards as your adapter allows; `all` is true when a worker serves every queue). For Solid Queue and GoodJob, per job class (top 50, last 5 minutes): the class name, processed and failed counts, and, for GoodJob, average and maximum run time in milliseconds (`null` on Solid Queue, which does not record a start time; Sidekiq sends no per-class data). Queue names are cut at 120 characters and class names at 200. Arguments, errors and job ids are never read. Each of these is read from your job store by the web process, and any that cannot be read is left out.
- Solid Queue only: your recurring jobs from `config/recurring.yml` (or `SOLID_QUEUE_RECURRING_SCHEDULE`), under the current Rails environment. For each, the key, the class name and the schedule text, and for its recent runs (last 24 hours, newest 10 finished runs per job, plus any still running) an id, when it started or finished and whether it succeeded, failed or is running. Upstate turns these into check-in suggestions; nothing is monitored until you accept. A job's arguments and `command:` are never read.
- Whether your cache (Solid Cache or Redis) answers.
- For the last 15 minutes, the 25 slowest `Controller#action` names per minute, with request count, error count, a 12-bucket timing histogram, and total database time. A `dropped` count says how many further names that minute had.
- For the last 15 minutes, the job classes of the ActiveJob jobs this container ran, per minute: class name, runs, runs that raised and a 12-bucket run-time histogram. Never arguments, queue names, job ids or exception details.
- Request numbers (only when Upstate asks for them, see [Request numbers](#request-numbers)).

## What is never sent

No params, URLs or paths, row data, IP addresses, raw user agents, headers, cookies, job arguments or logs. SQL is never sent by default; with [Performance detail](#performance-detail-set-per-environment-in-upstate) turned on, a slow-request sample carries query text with every literal and bind value removed (see below). By default an error is only a count (a 5xx response or an unhandled exception), and exception classes and messages are not read. Queue names and job class names are sent as described above (code identifiers, never arguments). With error reports turned on, the exception class, a scrubbed message and backtrace frames are sent, as described next.

## Error reports (off by default)

Off until you turn it on in Upstate. Your app captures, queues and sends nothing while Error reporting is off in Upstate. To use it:

1. Upgrade to `upstate-rails` 0.9.1 or later and set `UPSTATE_HEALTH_TOKEN`.
2. In Upstate, turn on **Error reporting** for the environment (project Settings, owner or admin).

Within about five minutes your app starts sending. It asks Upstate in the background (`GET /ingest/v1/app-reports/settings`, with the health token and, once the process has run for a minute, its role, such as `web`) after boot and then about every five minutes, so turning it off in Upstate stops capture within the same time. Nothing waits on that request.

From a process that has run for a minute, that request also carries the process type, your app version and when the process started, even when Error reporting is off in Upstate, so a deploy can be confirmed while a process is idle. The type is `UPSTATE_ROLE` if you set it, `job` for Sidekiq, GoodJob and Solid Queue processes, and `web` for a process that has served a request. A console, `rails runner` or a Rake task sends none of it, and `UPSTATE_ERRORS=0` stops the request.

Just after boot the app does not yet know whether error reporting is on. It holds up to 20 errors (64 KB) in memory, with secrets already masked, and sends them when Upstate says it is on. They are thrown away if it says off, or if there is no answer within 30 seconds. A process that exits during that time asks once before it goes, within the two seconds it spends sending at exit; a process that is killed, or that fails before Rails has finished booting, reports nothing.

To keep error reporting off in an app whatever Upstate says, set `UPSTATE_ERRORS=0` (or `config.upstate.errors = false`): nothing is captured and the app never asks. `UPSTATE_ERRORS=1` (or `config.upstate.errors = true`) still forces error reporting on, and such an app asks Upstate only for the performance level; Upstate still accepts reports only while Error reporting is on for the environment.

While Error reporting is on, the gem sends unhandled errors from requests and jobs to `POST /ingest/v1/app-reports` on Upstate (`https://upstate.cloud`, or `UPSTATE_URL`), authenticated with `UPSTATE_HEALTH_TOKEN`, from a background thread. Reports are batched every 10 seconds or 50 errors, gzip-compressed, held in a bounded in-memory queue (oldest dropped first, at most 200 new errors a minute per process). Identical errors (same class, message and top in-app frames) waiting to be sent are folded into one item with a `count`, and over the per-minute limit a repeat of an error already waiting still raises that count, so repeats stay accurate; only a new error over the limit is dropped. Job names are cut to Upstate's rules (letters, digits, `_`, `:`, `#`, `/`, `.` and `-`, no spaces) before they are sent. The reporter never blocks or raises into a request or job. If Upstate refuses the token the reporter stops until the process restarts; if Error reporting is off it retries at most every 10 minutes; on rate limits and outages it backs off.

What an error report contains, and nothing else:

- The exception class, the message after scrubbing (at most 1 KB), when it happened, and whether it came from a `request` or a `job`.
- Backtrace frames: path relative to your app root (gem frames collapsed to `gem:<name>`), line number, method name, and whether it is your code. No source lines and no local variables.
- For a request: the route template (`/posts/:id`, never the path), the HTTP method, the status, a user-agent class (`bot`, `browser`, `mobile` or `api_client`, never the raw string), the `Controller#action`, and the request id.
- For a job: the job class, how long it waited in the queue, Active Job's job id and the attempt number, and later, for a job that was retried or discarded, whether it succeeded or gave up. Never arguments or queue names.
- This container's hostname, your app version (the first set of `UPSTATE_REVISION`, `APP_VERSION`, `KAMAL_VERSION`, `REVISION`), the reporter's name and version, and the process role.
- In a worker role (not `web`), the same per-minute job-run counts and run-time buckets the health endpoint reports, so separate worker containers are counted. A web container keeps reporting them through the health endpoint.

Messages are scrubbed before they leave your process: values of anything matching `Rails.application.config.filter_parameters` (in `key=value`, `"key":"value"` and `key: value` forms), email addresses, bearer and basic credentials, credentials inside URLs, JWTs, API-key-shaped strings, card-like numbers and long hex or base64 runs are replaced with `[FILTERED]`. Upstate scrubs again on arrival. Scrubbing is best effort: do not put secrets in exception messages.

Which errors count: every unhandled exception in a request or job, and handled errors only when you report them with `Rails.error.report(e, severity: :error)`. Exceptions Rails maps to a 4xx response (not found, bad request, routing errors) are left out, as is anything listed in `config.upstate.ignore_exceptions`.

Settings, in an initializer:

```ruby
Rails.application.config.upstate.errors = false                       # or UPSTATE_ERRORS=0: never capture or ask; true (or 1) forces it on
Rails.application.config.upstate.url = "https://upstate.cloud"        # or UPSTATE_URL
Rails.application.config.upstate.role = "job"                         # or UPSTATE_ROLE; detected by default
Rails.application.config.upstate.filter_parameters = [:order_note]    # added to filter_parameters
Rails.application.config.upstate.ignore_exceptions = ["Stripe::CardError"]
```

`bin/rails upstate:verify` shows the app switch (auto, on or off). In auto it says the app asks Upstate. It sends and asks nothing.

## Request numbers

Without kamal-proxy (not a Kamal deploy), and with Error reporting on, the app sends per-minute request counts, server errors and response-time buckets, in total and by route pattern (`GET /posts/:id`). No paths, parameters or query strings. Switch it off with `config.upstate.requests = false` or `UPSTATE_REQUESTS=0`.

## Performance detail (set per environment in Upstate)

Where a request's or job's time went, slow-request samples and N+1 hints, shown in Signals in Upstate. Your app collects and sends nothing for it until Upstate says to: the same background check as for error reports (`GET /ingest/v1/app-reports/settings`) returns the environment's **sampling level**, set in the environment's Settings under Monitoring. A level of off, a missing level, or an Upstate that predates it means nothing is collected, and the app does not even subscribe to query or template events. It also needs Error reporting on for the environment, because the detail travels in the same batches. `UPSTATE_ERRORS=0` (or `config.upstate.errors = false`) keeps it off too.

The levels:

- **Slowest**: samples for the slowest few endpoints each hour.
- **Above p95**: a sample for each endpoint's requests slower than that endpoint's p95 (the default).
- **All**: the slowest request of every endpoint every minute, and up to three per endpoint in the first 15 minutes after a process boots.

What is sent, in the same batches as error reports (`POST /ingest/v1/app-reports`, a `performance` section):

- Per minute, per `Controller#action` and per job class (the 25 busiest): request or run count, errors, a 12-bucket timing histogram, and milliseconds spent in the database, in views, in outbound HTTP, and in total.
- At most one sample per endpoint per minute, of the slowest request: its duration and status, and up to 8 spans (the longest queries, templates and outbound HTTP calls) with start offset, duration and nesting. A query is sent as its shape only: every string, number and bind value is removed (`WHERE email = ? AND id IN (?)`; some statements are sent without query text), then the message scrubber runs over it. A template is its name inside `app/views`. An outbound HTTP call is the method and host name only (an IP address is sent as `[ip]`), never the path, query, headers or body. A sample is at most 16 KB.
- N+1 hints: when one request ran the same query shape five or more times with different bind values, a fingerprint of the query shape, the shape itself (no values), how many times it ran, how many distinct binds, the total milliseconds, and the first line of your own code that ran it (a path relative to your app root and a line number, such as `app/models/post.rb:12`; never a gem's frame or an absolute path). The bind values are not sent.

All of it is worked out in your process, so values never leave it. A request or job keeps one small in-memory trace while it runs (spans are capped and the shortest are dropped first). The whole `performance` section is kept under 48 KB per batch.

## Follow a request (Signals)

Follow a request across your apps and jobs by its request ID; force a trace from code or with a token. In a controller, `upstate_trace only: [:create]` traces those actions, `upstate_trace` in a job class traces its runs, and `Upstate::Rails.force_trace!` traces the current request or job. `config.upstate.trace_propagate_hosts = ["api.internal.example.com"]` lists your own services that should receive the request ID; other hosts never do. `config.upstate.trace_rate_floor` raises the share of requests this app traces, and `config.upstate.trace = false` (or `UPSTATE_TRACE=0`) keeps it off. `config.upstate.trace_more_query_text = true` shows more query text in traces. Turning this on shows more query text. Literal values are still replaced.

## Queues and inbox tables

ActiveJob jobs, mailers and Active Storage jobs carry the trace on their own. When work waits somewhere Upstate can't see, such as a database inbox row or a custom queue, store the trace with it and pick it up when you process it, and the whole path shows as one request.

```ruby
# On write: save the current trace next to the work ({} when the request isn't traced).
Dispatch.create!(payload: payload, trace_context: Upstate::Rails.trace_context)

# On read: continue it around the processing.
Upstate::Rails.continue_trace(dispatch.trace_context, name: "IngressDispatch") do
  process(dispatch) # queries, HTTP calls and jobs enqueued here join the request
end
```

It adds one small step per piece of work, and each stored step counts as one performance sample. A missing or unrecognised trace just runs the block as normal, and it never starts a trace on its own.

## Install

```ruby
# Gemfile
gem "upstate-rails"
```

```sh
bundle install
bin/rails g upstate:install
```

The endpoint is off until `UPSTATE_HEALTH_TOKEN` is set. Without it, `/upstate/health` returns 404. With a missing or wrong token it returns 401.

## Kamal secrets

1. In Upstate, open the environment page and generate a health token. It is shown once.
2. Add it to `.kamal/secrets`:

   ```sh
   UPSTATE_HEALTH_TOKEN=<the token>
   ```

3. List it in `config/deploy.yml`:

   ```yaml
   env:
     secret:
       - UPSTATE_HEALTH_TOKEN
   ```

4. `kamal deploy`.

The generator appends a commented example to `config/deploy.yml` only when `UPSTATE_HEALTH_TOKEN` is not already in the file.

## Verify

```sh
curl -i -H "Authorization: Bearer $UPSTATE_HEALTH_TOKEN" https://your-app.example.com/upstate/health
```

You should get `200` and JSON starting with `"schema": 1`. A `503` means the database is not answering (the JSON says so). Anything with a slow, missing or erroring section reports that section as `null` and still returns the rest.

### Local check

```sh
bin/rails upstate:verify
```

Read-only. It sends nothing to Upstate and writes nothing (no cache probe, no job-system access, no action-rollup flush, no credential change), though it reads your database to build the response, as the endpoint does. It does not touch the cache, Sidekiq or other job systems, recurring-job tables or action rollups. It shows whether the reporter is on or disabled, the error reports switch (auto, on or off), that a token is present (its value is never printed), the reporter, Rails and Ruby versions, and that the endpoint rejects a wrong token, accepts the configured one and answers with schema 1 (the version it shows is your app version from those variables, not the gem's). It exits non-zero when something needs fixing and says what to do. It never runs on install, only when you invoke it.

To check production, run it inside the container:

```sh
kamal app exec --reuse 'bin/rails upstate:verify'
```

With no token in a development or test environment the check prints a `note` ("expected outside production") with this command and exits 0. Without a token in production it is a `FAIL`.

A passing local check does not prove Upstate is receiving data. After a deploy, run `upstate doctor` to see Configured, Connected and Fresh evidence from Upstate itself.

## Report progress for a durable queue

Register a callback in an initializer to report an application-owned inbox or outbox.

```ruby
Upstate::Rails.queue_progress = ->(now) {
  [{
    key: "webhook_inbox",
    oldest_eligible_at: WebhookInbox.eligible(now).minimum(:created_at),
    last_terminal_failure_at: WebhookInbox.failed.maximum(:updated_at),
    max_wait_seconds: 120,
    notifications: false
  }]
}
```

The callback runs when the authenticated endpoint is scraped. Use indexed, time-bounded reads and
return timestamps or `nil` for an empty result. Raise or omit the sample when the queue cannot be
read. Use a stable queue key and age eligible work from when it first became due. Keep notifications
off until you see fresh readings in Upstate. Only the queue key, timestamps, deadline and
notification setting are sent. Local verification skips this callback.

## Good to know

- The route is added ahead of your routes, so a catch-all route cannot hide it.
- The path is excluded from `config.host_authorization` and from the `force_ssl` redirect, because the observer calls the container's private IP over plain HTTP. Nothing else changes in those settings.
- Action timings are kept in memory per Puma worker and written to `Dir.tmpdir/upstate-rails/<pid>.json` about once a minute (not on every request). The endpoint merges the files of live processes. Files older than 20 minutes are ignored.
- Sidekiq keeps lifetime counters only, so `processed_last_5m` and `failed_last_5m` are `null` until the gem has seen two readings at least 30 seconds apart in one process.
- `process` describes the single Puma worker that answered the request. Workers are not merged, so successive readings may come from different workers.
- In Puma cluster mode, a worker answering the request sees the other workers through the master's last snapshot, so Puma numbers are best effort.
- Requires Ruby 3.1+ and Rails 7.1+. No other runtime gems.

## Migrating from the v0 controller

If you copied `upstate_health_controller.rb` and its route into your app, remove both: delete `app/controllers/upstate_health_controller.rb` and the `get "/upstate/health"` line in `config/routes.rb`. Keep the same `UPSTATE_HEALTH_TOKEN`. The gem's response is a superset of the v0 response (including the same `solid_queue` block), so Upstate keeps working through the change.

## Development

```sh
bundle install
bundle exec rake test
BUNDLE_GEMFILE=gemfiles/rails_7_2.gemfile bundle install && BUNDLE_GEMFILE=gemfiles/rails_7_2.gemfile bundle exec rake test
```

CI runs Rails 7.2 and 8.0 on Ruby 3.2 to 3.4.

## License

MIT.
