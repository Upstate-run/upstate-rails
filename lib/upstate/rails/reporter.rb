# frozen_string_literal: true

require "net/http"
require "uri"
require "zlib"
require "stringio"
require "socket"
require "securerandom"

module Upstate
  module Rails
    # Pushes scrubbed error items (and, in worker roles, job runs) to Upstate from a background
    # thread. Fail-open by construction: enqueueing is a bounded, non-blocking memory write, and
    # everything the thread does is rescued. Idle until something is queued.
    class Reporter
      PATH = "/ingest/v1/app-reports"
      SCHEMA = 1
      INTERVAL = 10 # seconds between batches
      BATCH_ITEMS = 50
      MAX_QUEUE = 500
      RUN_KEYS = %w[run_id attempt max_attempts retry_in].freeze
      MAX_PER_MINUTE = 200 # new errors queued per minute per process; repeats of a queued error still count
      MAX_COUNT = 1_000_000 # the contract's ceiling for errors[].count
      KEY_FRAMES = 3 # top in-app frames that identify "the same error"
      MAX_WIRE_BYTES = 256 * 1024
      MAX_RAW_BYTES = 1_000_000
      MAX_BACKOFF = 600
      DISABLED_RETRY = 600
      JOB_RUN_MINUTES = 15
      MAX_HELD = 20 # errors held before Upstate's first answer
      MAX_HELD_BYTES = 64 * 1024
      EXIT_WAIT = 2 # seconds the exit-time flush may take

      # The app version reports and settings checks name.
      def self.app_version
        VERSION_ENV.map { |k| ENV[k] }.find { |v| !v.to_s.strip.empty? }&.strip.to_s.then { |v| v.empty? ? "unknown" : v[0, 128] }
      end

      def self.instance
        @instance ||= new
      end

      # Replaces the singleton (tests).
      def self.reset!
        @instance&.stop
        @instance = nil
      end

      attr_reader :halted, :dropped, :skipped_job_names

      def initialize(sender: nil, clock: -> { Time.now }, thread: true)
        @threaded = thread
        @sender = sender || method(:post)
        @clock = clock
        @mutex = Mutex.new
        @wake = ConditionVariable.new
        @flush_lock = Mutex.new
        reset_state
      end

      # True while the server has said stop (401, schema) or reporting is off (403, retried every
      # 10 minutes). Callers skip the capture work entirely.
      def paused?
        return true if @halted

        @paused_until && @clock.call.to_f < @paused_until
      end

      # Never blocks, never raises. Drops the oldest item when full. An error identical to one
      # still waiting (same kind, class, scrubbed message, action or worker, and top in-app frames) adds to that
      # item's `count` instead of taking a slot, also past the per-minute cap, so repeats stay
      # honest; only a new error over the cap is dropped (and counted in `dropped`).
      #
      # `generation:` is the value of `generation` read before the caller decided reporting was
      # on; an item built across a discard (reporting went off meanwhile) is refused.
      def enqueue(item, generation: nil)
        return false if paused?

        @mutex.synchronize do
          reset_state if @pid != Process.pid
          return false if generation && generation != @generation
          return false unless insert(item)

          ensure_thread
          @wake.signal if @queue.size >= BATCH_ITEMS
        end
        true
      rescue StandardError
        false
      end

      # What became of a failed job run. Queued apart from errors, at most MAX_QUEUE, the oldest
      # dropped and counted. Before Upstate's first answer it is held with the held errors, and
      # sent or thrown away with them. Never blocks on the network, never raises.
      #
      # `generation:` as for `enqueue`.
      def job_outcome(item, generation: nil)
        return false if paused?

        @mutex.synchronize do
          reset_state if @pid != Process.pid
          if Errors.holding?
            if @held_outcomes.size >= MAX_QUEUE
              @held_outcomes.shift
              @held_outcomes_dropped += 1
            end
            @held_outcomes << item
          else
            return false if generation && generation != @generation
            return false unless Errors.enabled?

            if @outcomes.size >= MAX_QUEUE
              @outcomes.shift
              @outcomes_dropped += 1
            end
            # With how many errors had been queued: it goes once those have left the queue.
            @outcomes << [@appended, item]
            ensure_thread
          end
        end
        true
      rescue StandardError
        false
      end

      # Keeps one error from before Upstate's first answer, apart from the queue: nothing held is
      # ever sent from here. A repeat adds to the count; past either limit a new error is dropped
      # and counted, so the first ones after boot are kept. Returns :answered, holding nothing,
      # when the answer has arrived meanwhile.
      def hold(item)
        @mutex.synchronize do
          reset_state if @pid != Process.pid
          return :answered if Settings.instance.answered?
          return false unless Settings.instance.hold_remaining > 0

          key = coalesce_key(item)
          # With no slot left, another run of a held error is counted with it, without its run.
          if !@held[key] && @held.size >= MAX_HELD && (found = held_like(item))
            key, item = found
          end
          if (held = @held[key])
            held["count"] = [item_count(held) + item_count(item), MAX_COUNT].min
            return true
          end
          bytes = @held_bytes + JSON.generate(item).bytesize
          if @held.size >= MAX_HELD || bytes > MAX_HELD_BYTES
            @held_dropped += 1
            return false
          end
          @held[key] = item
          @held_bytes = bytes
        end
        true
      rescue StandardError
        false
      end

      def held_size = @mutex.synchronize { @pid == Process.pid ? @held.size : 0 }

      # Upstate answered for the first time: what was held joins the queue when `on`, else it
      # is thrown away. The block publishes the answer, under the same lock.
      def release_held(on)
        @mutex.synchronize do
          reset_state if @pid != Process.pid
          yield if block_given?
          held = @held.values
          dropped = @held_dropped
          outcomes = @held_outcomes
          outcomes_dropped = @held_outcomes_dropped
          clear_held
          # An `off` since the answer has discarded, or will once this lock is free.
          next unless on && Settings.instance.mode != :off && !@halted && !(held.empty? && outcomes.empty?)

          held.each { |item| insert(item) }
          @dropped += dropped
          @outcomes.concat(outcomes.map { |item| [@appended, item] })
          @outcomes_dropped += outcomes_dropped
          @released = true
          @send_now = true
          ensure_thread
          @wake.signal
        end
      rescue StandardError
        nil
      end

      # The wait for an answer is over: frees what was held.
      def expire_held
        @mutex.synchronize { clear_held }
      end

      # Bumped by every discard (reporting went off), so work begun before it can be refused.
      def generation
        @mutex.synchronize do
          reset_state if @pid != Process.pid # a forked child starts from its own state
          @generation
        end
      end

      # Throws away everything queued or waiting for a retry (reporting went off in Upstate).
      def discard!
        @mutex.synchronize do
          @queue.clear
          @index.clear
          @run_bases.clear
          @outcomes.clear
          @outcomes_dropped = 0
          @pending = nil
          Tracing.discard!
          Requests.instance.clear
          @dropped = 0
          @failures = 0
          @retry_at = nil
          # A flush already holding batch parts must neither send them nor restore them.
          @generation += 1
        end
        true
      rescue StandardError
        false
      end

      # Auto settings turned reporting back on: a pause that came from a 403 `reporting_disabled`
      # no longer applies. (A forced-on app never goes through here and keeps its cooldown.)
      def resume!
        @paused_until = nil
        true
      end

      def queue_size = @mutex.synchronize { @queue.size + pending_size }

      # Cheap, lock-free check for the request path: starts the thread if it is not running in this
      # process (a web process starts it for performance detail without waiting for an error).
      def ensure_running
        return if @pid == Process.pid && @thread&.alive?

        start
      end

      # Starts the thread now (worker roles push job runs without waiting for an error).
      def start
        @mutex.synchronize do
          reset_state if @pid != Process.pid
          ensure_thread unless @halted
        end
      rescue StandardError
        nil
      end

      # Sends what is queued now (batches of up to 50). Used by the thread, at exit and in tests.
      # Returns the number of items handed to the server (accepted or deliberately dropped).
      def flush(deadline: nil, wait: true)
        return 0 unless wait ? (@flush_lock.lock && true) : @flush_lock.try_lock

        # A forked child must not send what it inherited.
        @mutex.synchronize { reset_state if @pid != Process.pid }
        @deadline = deadline
        sent = 0
        # One generation for the whole flush: if reporting goes off meanwhile, it ends here.
        generation = @generation
        loop do
          return sent if @generation != generation
          # Also stops a flush that began just after reporting went off.
          return sent unless sending?
          return sent if paused?
          return sent if @retry_at && @clock.call.to_f < @retry_at && deadline.nil?

          # A failed batch is resent exactly as it was, with the same batch_id, before anything
          # newer goes out, so a request whose 202 was lost is never counted twice.
          parts = @pending || interrupted_parts
          unless parts
            batch, dropped = take_batch
            job_runs = job_runs_payload
            performance = performance_payload
            requests = requests_payload
            trace_gen = Tracing.generation
            trace = Tracing.take_section
            outcomes, outcomes_dropped = take_outcomes
            return sent if batch.empty? && job_runs.empty? && outcomes.empty? && dropped.zero? && performance.nil? && trace.nil? && requests.nil?

            parts = build_parts(batch, job_runs, dropped, performance, trace, trace_gen, requests, outcomes, outcomes_dropped)
          end
          @pending = nil
          result = deliver(parts, generation)
          sent += result.sent
          return sent if result.retry || (deadline && @clock.call.to_f > deadline)
        end
      rescue StandardError
        sent || 0
      ensure
        @deadline = nil
        @flush_lock.unlock if @flush_lock.owned?
      end

      def stop
        @stopped = true
        @mutex.synchronize { @wake.broadcast }
        @thread&.join(1) unless @thread == Thread.current
      rescue StandardError
        nil
      end

      # Best-effort final flush when the process exits; bounded to two seconds.
      def flush_at_exit
        held, released = @mutex.synchronize do
          # A forked child must not send what it inherited: the parent sends that.
          reset_state if @pid != Process.pid
          clear_held unless nothing_held? || Errors.holding?
          [!nothing_held?, @released]
        end
        return flush_aside_at_exit(ask: held) if held || released
        return if nothing_to_flush?

        # A flush already in flight is left to finish or die with the process.
        flush(deadline: @clock.call.to_f + EXIT_WAIT, wait: false)
      rescue StandardError
        nil
      end

      private

      def nothing_to_flush?
        paused? || !sending? || (@queue.empty? && @outcomes.empty? && @pending.nil? && job_runs_payload.empty? && performance_payload.nil? && requests_payload.nil? && !Requests.instance.claimed && !Tracing.pending?)
      end

      # For a process that held errors. Still held: ask once. Released: the reporter thread may
      # be sending them, and `flush` waits for that. Both run aside so that the exit never takes
      # longer than the usual deadline.
      def flush_aside_at_exit(ask:)
        deadline = @clock.call.to_f + EXIT_WAIT
        worker = Thread.new do
          Settings.instance.check_for_exit! if ask
          flush(deadline: deadline)
        end
        worker.report_on_exception = false
        worker.kill unless worker.join(EXIT_WAIT)
      end

      # The queue's one way in, for a lock holder: a repeat is counted, a new error is held to the
      # minute limit, and a full queue loses its oldest. False when the error was dropped.
      def insert(item)
        key = coalesce_key(item)
        return count_with(@index[key], item) if @index[key]

        now = @clock.call.to_i / 60
        if @minute != now
          @minute = now
          @minute_count = 0
        end
        if (@minute_count += 1) > MAX_PER_MINUTE
          # Over the limit a job error gives up its run, so that it can be counted with its likes.
          item = without_run(item)
          key = coalesce_key(item)
          return count_with(@index[key], item) if @index[key]

          unless @run_bases.fetch(key, 0) > errors_gone
            @dropped += item_count(item)
            return false
          end
        end
        if @queue.size >= MAX_QUEUE
          evicted = @queue.shift
          forget(evicted)
          @dropped += item_count(evicted)
        end
        @queue << item
        @appended += 1
        @index[key] = item
        bare = without_run(item)
        note_run_base(coalesce_key(bare)) unless bare.equal?(item)
        true
      end

      # Errors that have left the queue. It is first in, first out, so the nth one queued is
      # still in it while n is above this.
      def errors_gone = @appended - @queue.size

      # Per run-less key, the last queued error of a run. Entries for errors gone from the queue
      # are cleared out once there are more than the queue holds.
      def note_run_base(key)
        @run_bases[key] = @appended
        @run_bases.delete_if { |_, last| last <= errors_gone } if @run_bases.size > MAX_QUEUE
      end

      def count_with(queued, item)
        queued["count"] = [item_count(queued) + item_count(item), MAX_COUNT].min
        true
      end

      def without_run(item)
        context = item["context"]
        return item unless context.is_a?(Hash) && context["run_id"]

        item.merge("context" => context.except(*RUN_KEYS))
      end

      # The held error that is the same as `item` but for its run, stripped of it: [key, item].
      def held_like(item)
        bare = without_run(item)
        key = coalesce_key(bare)
        # A count already kept without a run is the one to add to.
        return [key, bare] if @held[key]

        old, held = @held.find { |_, other| coalesce_key(without_run(other)) == key }
        return unless held

        @held.delete(old)
        @held[key] = without_run(held)
        [key, bare]
      end

      # An outcome goes once the errors queued before it have, so none is sent ahead of its own.
      def take_outcomes
        @mutex.synchronize do
          taken = []
          taken << @outcomes.shift.last while taken.size < BATCH_ITEMS && @outcomes.first && @outcomes.first.first <= errors_gone
          dropped = @outcomes_dropped
          @outcomes_dropped = 0
          [taken, dropped]
        end
      end

      def nothing_held? = @held.empty? && @held_outcomes.empty?

      def clear_held
        @held = {}
        @held_bytes = 0
        @held_dropped = 0
        @held_outcomes = []
        @held_outcomes_dropped = 0
      end

      def reset_state
        @pid = Process.pid
        @queue = []
        @index = {}
        @run_bases = {}
        @appended = 0
        @outcomes = []
        @outcomes_dropped = 0
        @dropped = 0
        @skipped_job_names = 0
        @minute = nil
        @minute_count = 0
        @failures = 0
        @retry_at = nil
        @pending = nil
        @halted = nil
        @paused_until = nil
        @thread = nil
        @stopped = false
        @job_runs_sent_through = nil
        @performance_sent_through = nil
        @logged = {}
        @generation = 0
        @send_now = false
        @released = false
        clear_held
      end

      def ensure_thread
        return if !@threaded || @thread&.alive?

        @thread = Thread.new { run }
        @thread.name = "upstate-reporter"
        @thread.report_on_exception = false
      end

      def run
        until @stopped || @halted
          @mutex.synchronize do
            @wake.wait(@mutex, INTERVAL) unless @stopped || @send_now || (@queue.size >= BATCH_ITEMS && !backing_off?)
            @send_now = false
          end
          break if @stopped

          # Off in Upstate (or switched off): nothing is sent and nothing stays queued.
          sending? ? flush : discard!
        end
      rescue StandardError
        nil
      end

      # Something may go out: error reporting is on, or Upstate has asked for performance detail.
      def sending?
        Errors.enabled? || Performance.enabled? || Tracing.enabled?
      end

      def backing_off?
        !!@retry_at && @clock.call.to_f < @retry_at
      end

      def take_batch
        @mutex.synchronize do
          batch = @queue.shift(BATCH_ITEMS)
          batch.each { |item| forget(item) }
          @run_bases.clear if @queue.empty?
          [batch, @dropped]
        end
      end

      def pending_size
        @pending ? @pending.sum { |part| part[:batch].size } : 0
      end

      def coalesce_key(item)
        # The top in-app frames, else the top frames, as the server's fingerprint does.
        all = Array(item["frames"]).select { |f| f.is_a?(Hash) }
        in_app = all.select { |f| f["in_app"] == true }
        frames = (in_app.empty? ? all : in_app).first(KEY_FRAMES)
        ctx = item["context"].is_a?(Hash) ? item["context"] : {}
        [item["kind"], item["class"], item["message"], item["at"].to_s[0, 13], ctx["controller_action"], ctx["worker"], frames.map { |f| [f["path"], f["fn"] || f["label"], f["line"]] }, ctx["run_id"], ctx["attempt"]]
      end

      def item_count(item)
        n = item["count"]
        n.is_a?(Integer) && n >= 1 ? [n, MAX_COUNT].min : 1
      end

      def forget(item)
        key = coalesce_key(item)
        @index.delete(key) if @index[key].equal?(item)
      end

      # Closed minutes of this process's job runs, for worker roles only (a polled web container's
      # own job_runs win on the server, so sending them would be ignored).
      def job_runs_payload
        return [] if Upstate::Rails.config.role == "web"

        rollup = Upstate::Rails.job_rollup
        floor = @clock.call.to_i / 60 - JOB_RUN_MINUTES
        rollup.closed_minutes(@clock.call).filter_map do |minute, closed|
          next if minute <= (@job_runs_sent_through || floor) || minute < floor

          items = job_run_items(closed[:items])
          {minute: Time.at(minute * 60).utc.strftime("%Y-%m-%dT%H:%M:00Z"), minute_epoch: minute, items: items, dropped: [closed[:total] - closed[:items].size, 0].max}
        end.sort_by { |m| m[:minute_epoch] }
      rescue StandardError
        []
      end

      # Names are cut to the contract's rules (word characters and `: # / . -`, no spaces) so a
      # batch is never refused for one. Names that collapse onto each other are merged; a name with
      # nothing usable is skipped and counted in `skipped_job_names`.
      def job_run_items(items)
        merged = {}
        items.each do |name, e|
          clean = Scrubber.job_name(name)
          if clean.nil?
            @skipped_job_names += 1
            next
          end
          if (m = merged[clean])
            m["count"] += e["count"]
            m["errors"] += e["errors"]
            m["duration_buckets"] = m["duration_buckets"].zip(e["buckets"]).map { |a, b| a + b }
          else
            merged[clean] = {"name" => clean, "count" => e["count"], "errors" => e["errors"], "duration_buckets" => e["buckets"].dup}
          end
        end
        merged.values
      end

      # The performance section for closed minutes not yet sent: {section:, through:} or nil.
      def performance_payload
        return nil unless Performance.enabled?

        Performance.instance.payload(@performance_sent_through)
      rescue StandardError
        nil
      end

      # Request numbers that were on their way when the thread sending them died: they go again,
      # alone and under the same batch_id, so the server counts them once.
      def interrupted_parts
        claim = Requests.instance.claimed
        return nil unless claim

        unless Requests.enabled?
          Requests.instance.settle(claim[:requests][:through])
          return nil
        end
        [{batch: [], job_runs: [], dropped: 0, performance: nil, trace: nil, requests: claim[:requests], id: claim[:id], outcomes: [], outcomes_dropped: 0}]
      end

      # Closed minutes of request numbers not yet accepted: {section:, through:} or nil.
      def requests_payload
        return nil unless Requests.enabled?

        Requests.instance.section
      end

      def body(part)
        batch, job_runs, dropped = part.values_at(:batch, :job_runs, :dropped)
        payload = {
          "schema" => SCHEMA,
          "batch_id" => part[:id],
          "reporter" => {"name" => "upstate-rails", "version" => Upstate::Rails::VERSION},
          "hostname" => hostname,
          "version" => app_version,
          "role" => Upstate::Rails.config.role,
          # What Upstate counts as part of the app, by the same rule as the settings check;
          # nil means this process does not count. `role` only attributes what is sent.
          "process" => Running.process
        }
        payload["errors"] = batch unless batch.empty?
        unless job_runs.empty?
          payload["job_runs"] = job_runs.map { |m| {"minute" => m[:minute], "items" => m[:items], "dropped" => m[:dropped]} }
        end
        payload["job_outcomes"] = part[:outcomes] unless Array(part[:outcomes]).empty?
        lost = {"errors" => dropped, "job_outcomes" => part[:outcomes_dropped].to_i}.select { |_, n| n > 0 }
        payload["dropped"] = lost unless lost.empty?
        payload["performance"] = part[:performance][:section] if part[:performance] && part[:performance][:section]
        payload["trace"] = part[:trace] if part[:trace]
        payload["requests"] = part[:requests][:section] if part[:requests]
        payload
      end

      def hostname
        name = Socket.gethostname.to_s.gsub(/[^A-Za-z0-9_.\-]/, "")[0, 64]
        name.empty? ? "unknown" : name
      rescue StandardError
        "unknown"
      end

      VERSION_ENV = %w[UPSTATE_REVISION APP_VERSION KAMAL_VERSION REVISION].freeze

      def app_version = self.class.app_version

      Result = Struct.new(:retry, :sent)

      def new_batch_id = SecureRandom.uuid

      # Splits a batch that is too big for one request (once, in half; the job runs and the drop
      # count ride on the first half). Every part gets its own batch_id.
      def build_parts(batch, job_runs, dropped, performance = nil, trace = nil, trace_gen = nil, requests = nil, outcomes = [], outcomes_dropped = 0)
        part = {batch: batch, job_runs: job_runs, dropped: dropped, performance: performance, trace: trace, trace_gen: trace_gen, requests: requests, id: new_batch_id, outcomes: outcomes, outcomes_dropped: outcomes_dropped}
        raw = JSON.generate(body(part))
        if (raw.bytesize > MAX_RAW_BYTES || gzip(raw).bytesize > MAX_WIRE_BYTES) && batch.size > 1
          half = batch.size / 2
          [
            {batch: batch.first(half), job_runs: job_runs, dropped: dropped, performance: performance, trace: trace, trace_gen: trace_gen, requests: requests, id: new_batch_id, outcomes: [], outcomes_dropped: 0},
            # Outcomes follow the last of the errors.
            {batch: batch.drop(half), job_runs: [], dropped: 0, performance: nil, trace: nil, id: new_batch_id, outcomes: outcomes, outcomes_dropped: outcomes_dropped}
          ]
        else
          [part]
        end
      end

      # Sends the parts in order. A part that must be retried is kept, with the parts behind it,
      # unchanged. Returns a Result: whether to back off and how many items were handled.
      def deliver(parts, generation)
        sent = 0
        parts.each_with_index do |part, index|
          # Reporting went off since this flush took the parts: send nothing more.
          return Result.new(false, sent) if @generation != generation

          part = parts[index] = without_trace(part) if part[:trace] && (!Tracing.enabled? || part[:trace_gen] != Tracing.generation)
          next if part.nil?

          part = parts[index] = without_performance(part) if part[:performance] && (!Performance.enabled? || part[:performance][:epoch] != Performance.instance.epoch)
          next if part.nil?

          if part[:requests] && (!Requests.enabled? || part[:requests][:generation] != Requests.instance.generation)
            Requests.instance.settle(part[:requests][:through])
            part = parts[index] = without_requests(part)
          end
          next if part.nil?

          Requests.instance.claim(part[:id], part[:requests]) if part[:requests]

          if deliver_once(part) == :retry
            @mutex.synchronize { @pending = parts.drop(index) if @generation == generation }
            return Result.new(true, sent)
          end
          sent += part[:batch].size
          @job_runs_sent_through = part[:job_runs].map { |m| m[:minute_epoch] }.max || @job_runs_sent_through
          if part[:performance]
            advance_performance(part[:performance])
          end
          Requests.instance.settle(part[:requests][:through]) if part[:requests]
          return Result.new(false, sent) if paused? # told to stop: the rest is dropped
        end
        Result.new(false, sent)
      end

      # The performance setting went off while a batch waited for a retry. What else it carries
      # (errors, job runs, the drop count) goes out under the same batch_id, because the server
      # deduplicates on it and a lost acknowledgement must not count the errors twice. The
      # performance cursor is kept so those minutes are not collected again. A part that carried
      # nothing else is not sent, but its cursor still advances.
      def without_performance(part)
        if part[:batch].empty? && part[:job_runs].empty? && Array(part[:outcomes]).empty? && part[:dropped].zero? && part[:trace].nil? && part[:requests].nil?
          advance_performance(part[:performance].merge(section: nil)) # nothing delivered: no quota is used
          return nil
        end

        part.merge(performance: {through: part[:performance][:through], epoch: part[:performance][:epoch], section: nil})
      end

      # Tracing went off while a batch waited for a retry: its steps are not sent. What else it
      # carries goes out under the same batch_id; a part that carried nothing else is dropped.
      def without_trace(part)
        return part.merge(trace: nil) if !part[:batch].empty? || !part[:job_runs].empty? || !Array(part[:outcomes]).empty? || !part[:dropped].zero? || part[:performance] || part[:requests]

        nil
      end

      # Upstate stopped asking while a batch waited for a retry (even if it asks again by now): its
      # request numbers were dropped and are not sent.
      # What else it carries goes out under the same batch_id; a part with nothing else is dropped.
      def without_requests(part)
        return part.merge(requests: nil) if !part[:batch].empty? || !part[:job_runs].empty? || !Array(part[:outcomes]).empty? || !part[:dropped].zero? || part[:performance] || part[:trace]

        nil
      end

      # The minutes up to `through` are done with: remember it and let the collector drop them.
      def advance_performance(performance)
        @performance_sent_through = performance[:through]
        Performance.instance.release(@performance_sent_through, performance[:section] ? performance[:section]["samples"].size : 0)
      end

      def deliver_once(part)
        gz = gzip(JSON.generate(body(part)))
        status, headers, parsed = @sender.call(gz)
        outcome = handle(status, headers, parsed)
        # The dropped count was reported (or deliberately discarded with the batch): consume it.
        @mutex.synchronize { @dropped = [@dropped - part[:dropped], 0].max } unless outcome == :retry
        outcome
      rescue StandardError
        backoff(nil)
        :retry
      end

      def handle(status, headers, parsed)
        code = parsed.is_a?(Hash) ? parsed.dig("error", "code") : nil
        case status
        when 202
          @failures = 0
          @retry_at = nil
          :ok
        when 401
          halt!("unauthorized", "the health token was rejected; error reports stay off until the process restarts")
          :drop
        when 403
          @paused_until = @clock.call.to_f + DISABLED_RETRY
          # In auto the app stops capturing until Upstate says on again.
          Settings.instance.turn_off! if Upstate::Rails.config.errors_mode == :auto
          @mutex.synchronize { @queue.clear; @index.clear }
          log_once("disabled", "error reporting is off for this environment in Upstate; retrying in 10 minutes")
          :drop
        when 422
          if code == "unsupported_schema"
            halt!("unsupported_schema", "this Upstate server does not accept this reporter's schema; upgrade upstate-rails or Upstate")
          else
            details = parsed.dig("error", "details") if parsed.is_a?(Hash)
            where = details.is_a?(Hash) ? "#{Scrubber.short(details["path"], 120)}: #{Scrubber.short(details["reason"], 120)}" : "invalid report"
            log_once("invalid", "Upstate rejected a report (#{where}); batch dropped")
          end
          :drop
        when 429, 503, 500..599
          backoff(retry_after(headers, status == 503 ? 10 : 60))
          :retry
        when 413, 400, 415
          log_once("rejected", "Upstate rejected a report (HTTP #{status}); batch dropped")
          :drop
        else
          log_once("unexpected", "unexpected response from Upstate (HTTP #{status}); batch dropped")
          :drop
        end
      end

      def halt!(reason, message)
        @halted = reason
        @mutex.synchronize { @queue.clear; @index.clear }
        log_once(reason, message)
      end

      def retry_after(headers, default)
        value = headers && (headers["retry-after"] || headers["Retry-After"])
        seconds = if value.to_s.strip.match?(/\A\d+\z/)
          value.to_i
        else
          # An HTTP-date, relative to the reporter clock.
          (Time.httpdate(value.to_s.strip) - @clock.call).ceil
        end
        seconds > 0 ? [seconds, MAX_BACKOFF].min : default
      rescue ArgumentError
        default
      end

      # Doubles on consecutive failures, capped at 10 minutes.
      def backoff(base)
        @failures += 1
        base ||= 10
        wait = [base * (2**(@failures - 1)), MAX_BACKOFF].min
        @retry_at = @clock.call.to_f + wait
      end

      def log_once(key, message)
        return if @logged[key]

        @logged[key] = true
        ::Rails.logger&.warn("[upstate] #{message}")
      rescue StandardError
        nil
      end

      def gzip(raw)
        io = StringIO.new("".b)
        gz = Zlib::GzipWriter.new(io, Zlib::DEFAULT_COMPRESSION)
        gz.write(raw)
        gz.close
        io.string
      end

      # Real transport. Returns [status, headers, parsed_body]. Short timeouts; no keep-alive.
      def post(gz)
        uri = URI.join(Upstate::Rails.config.url, PATH)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        # At exit the whole request must fit the remaining budget.
        budget = @deadline ? [@deadline - @clock.call.to_f, 0.2].max : nil
        http.open_timeout = [3, budget].compact.min
        http.read_timeout = [5, budget].compact.min
        http.write_timeout = [5, budget].compact.min
        request = Net::HTTP::Post.new(uri.request_uri)
        request["Authorization"] = "Bearer #{ENV["UPSTATE_HEALTH_TOKEN"]}"
        request["Content-Type"] = "application/json"
        request["Content-Encoding"] = "gzip"
        request["User-Agent"] = "upstate-rails/#{Upstate::Rails::VERSION}"
        request.body = gz
        response = http.request(request)
        parsed = begin
          JSON.parse(response.body.to_s[0, 8192])
        rescue JSON::ParserError
          nil
        end
        [response.code.to_i, response.to_hash.transform_values(&:first), parsed]
      end
    end
  end
end
