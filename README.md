# upstate-rails

Rails app health for [Upstate](https://upstate.cloud): boot facts, migrations, database health, Puma, jobs, and the slowest actions. Counts only.

The gem adds one endpoint, `GET /upstate/health`. Upstate's host observer reads it from inside your server, over your private Docker network, every minute. Nothing else is installed, and nothing is sent anywhere by the gem itself.

## What is sent

- App version (`APP_VERSION`, else `KAMAL_VERSION`, else `unknown`), Rails and Ruby versions, whether YJIT is on, when the process booted.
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

## What is never sent

No params, URLs or paths, SQL, row data, IP addresses, user agents, headers, cookies, job arguments, exception classes or messages, logs, or traces. An error is only a count (a 5xx response or an unhandled exception). Queue names and job class names are sent as described above (code identifiers, never arguments).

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

Read-only. It sends nothing to Upstate and writes nothing (no cache probe, no job-system access, no action-rollup flush, no credential change), though it reads your database to build the response, as the endpoint does. It does not touch the cache, Sidekiq or other job systems, recurring-job tables or action rollups. It shows whether the reporter is on or disabled, that a token is present (its value is never printed), the reporter, Rails and Ruby versions, and that the endpoint rejects a wrong token, accepts the configured one and answers with schema 1 (the version it shows is your `APP_VERSION` or `KAMAL_VERSION`, not the gem's). It exits non-zero when something needs fixing and says what to do. It never runs on install, only when you invoke it.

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
