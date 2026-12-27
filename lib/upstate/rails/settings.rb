# frozen_string_literal: true

require "net/http"
require "uri"
require "json"

module Upstate
  module Rails
    # Asks Upstate whether Error reporting is on for this environment, so an app needs no error
    # switch of its own. Used only while the app switch is unset (`config.upstate.errors_mode` is
    # `:auto`); a forced-on or forced-off app never asks.
    #
    # `GET /ingest/v1/app-reports/settings` with the health token answers
    # `{"errors": "off" | "counts" | "details", "performance": "off" | "slowest" | "above_p95" | "all",
    # "check_after": 300}`. `performance` is the environment's sampling level (Signals): how much
    # per-request time breakdown and slow-request detail this app collects and sends. Missing or
    # unknown means off, as it does for a server that predates it, and so does `errors: "off"`,
    # because a push is refused while Error reporting is off.
    #
    # * `"requests": true` asks for request numbers (`Requests`). Absent means no.
    # * The answer starts as `:off`. A background thread asks shortly after boot and then every
    #   `check_after` seconds (plus or minus 10%); a request or job never waits for it.
    # * Nothing is sent while the last answer is `:off`, and once Upstate has answered `off`
    #   nothing is captured or queued either.
    # * Until the first answer, and for 30 seconds after boot (or a fork) at most, a few errors
    #   are held in memory (`Reporter#hold`): sent if the answer is on, dropped otherwise.
    # * A failed check (network error, 5xx, 429, an unreadable answer) keeps the last answer and
    #   retries after 60 seconds, doubling up to `check_after`.
    # * 401, 403 and 404 (an older Upstate without this endpoint, or a token it does not know yet)
    #   leave the answer `:off` and ask again after 15 minutes.
    # * A push answered 403 `reporting_disabled` turns the answer off until the next check.
    # * The request names the process, its version and when it started (`Running`).
    #
    # The token is sent only as the bearer. Nothing from the answer is logged.
    class Settings
      PATH = "/ingest/v1/app-reports/settings"
      MODES = %w[off counts details].freeze
      SAMPLING = %w[slowest above_p95 all].freeze
      DEFAULT_CHECK_AFTER = 300
      MIN_CHECK_AFTER = 60
      MAX_CHECK_AFTER = 3600
      RETRY_BASE = 60
      REJECTED_WAIT = 900
      FIRST_CHECK = 2 # seconds after the thread starts
      HOLD_SECONDS = 30 # the first check and its timeouts fit inside

      def self.instance
        @instance ||= new
      end

      # Replaces the singleton (tests).
      def self.reset!
        @instance&.stop
        @instance = nil
      end

      # True when this process was started to run `upstate:verify`.
      def self.verify_task?
        defined?(::Rake) && ::Rake.respond_to?(:application) &&
          ::Rake.application.top_level_tasks.any? { |name| name.to_s.start_with?("upstate:verify") }
      rescue StandardError
        false
      end

      # Plus or minus 10%.
      def self.jitter(seconds)
        spread = [seconds / 10, 1].max
        seconds - spread + rand(0..(2 * spread))
      end

      attr_reader :mode, :sampling, :failures, :check_after

      def initialize(fetcher: nil, thread: true, first_check: FIRST_CHECK, hold_for: HOLD_SECONDS)
        @hold_for = hold_for
        @fetcher = fetcher || method(:fetch)
        @threaded = thread
        @first_check = first_check
        @mutex = Mutex.new
        @wake = ConditionVariable.new
        reset_state
      end

      # True while the last answer is counts or details. Starts the background check on first
      # use (and again in a forked child, which inherits no thread). Never blocks, never raises.
      def active?
        ensure_thread
        @mode != :off
      rescue StandardError
        false
      end

      # Whether the last answer asks for request numbers.
      def requests? = @requests

      # Makes sure the background check is running in this process (a forked Puma or job worker
      # inherits no thread; the last answer is kept meanwhile). Cheap when it is.
      def ensure_polling
        ensure_thread
        nil
      rescue StandardError
        nil
      end

      # Whether Upstate has said on, off or no since this setting object was made.
      def answered? = @answered

      # Seconds left in which errors are held for the first answer; 0 once answered. A forked
      # child that inherits no answer gets its own wait.
      def hold_remaining
        return 0 if @answered

        if @hold_pid != Process.pid
          # The deadline first: another thread that sees the new pid must not read the old one.
          @hold_until = monotonic + @hold_for
          @hold_pid = Process.pid
        end
        [@hold_until - monotonic, 0].max
      end

      # At process exit, with errors held: asks once and applies only the error answer. The
      # caller bounds the time.
      def check_for_exit!
        status, body = @fetcher.call
        if status == 200 && body.is_a?(Hash) && MODES.include?(body["errors"])
          set_mode(body["errors"].to_sym)
          answered!(body["errors"] != "off")
        elsif [401, 403, 404].include?(status)
          # The regular check may have said on meanwhile: a refusal discards what that released.
          set_mode(:off)
          answered!(false)
        end
      rescue StandardError
        nil
      end

      # Turns the answer off until the next check (a push answered `reporting_disabled`).
      def turn_off!
        @mode = :off
        @sampling = :off
        set_requests({})
        Upstate::Rails.detach_performance!
        Performance.instance.discard!
        Tracing.apply(nil)
        Reporter.instance.discard!
        answered!(false)
      rescue StandardError
        nil
      end

      # Asks once, now, and applies the answer. Used by the thread and in tests. Never raises.
      def check!
        result = begin
          @fetcher.call
        rescue StandardError
          nil
        end
        apply(result)
      rescue StandardError
        @failures += 1
        retry_delay
      end

      def stop
        @stopped = true
        @mutex.synchronize { @wake.broadcast }
        @thread&.join(1) unless @thread == Thread.current
      rescue StandardError
        nil
      end

      private

      def reset_state
        @pid = Process.pid
        @mode = :off
        @sampling = :off
        @requests = false
        @failures = 0
        @check_after = DEFAULT_CHECK_AFTER
        @thread = nil
        @stopped = false
        @answered = false
        @hold_pid = @pid
        @hold_until = monotonic + @hold_for
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # The first answer (the mode is set before this): what was held is sent or dropped.
      # "Answered" is published inside the reporter's lock, in the step that moves the held
      # errors, so nothing (the exit flush above all) sees one without the other.
      def answered!(on)
        return if @answered

        Reporter.instance.release_held(on && @hold_until > monotonic) { @answered = true }
      end

      def ensure_thread
        return if !@threaded || @stopped
        return if @pid == Process.pid && @thread&.alive?

        @mutex.synchronize do
          if @pid != Process.pid
            # Forked: the thread (and the mutex state it held) did not come along. Keep the answer.
            @pid = Process.pid
            @thread = nil
            @stopped = false
          end
          next if @thread&.alive?

          @thread = Thread.new { run }
          @thread.name = "upstate-settings"
          @thread.report_on_exception = false
        end
      end

      def run
        early_at = early_deadline
        pause(@first_check)
        until @stopped
          early_at = nil if Running.uptime >= Running::AFTER # this check can name the process
          # `upstate:verify` asks nothing, even if the app booted this thread first. An app that
          # forces errors on still asks, for the sampling level only; one that turns it off never does.
          asking = Upstate::Rails.config.errors_mode != :off && !Upstate::Rails.verifying? && !Settings.verify_task?
          delay = asking ? check! : nil
          pause(within(delay || Settings.jitter(@check_after), early_at))
        end
      rescue StandardError
        nil
      end

      # When a process under a minute old should check again to name itself (`Running`), so a
      # deploy need not wait a full interval for it. Fixed before the first request, and kept
      # until a check starts with the process old enough. A forked child has its own thread and
      # so its own.
      def early_deadline
        wait = Running.early_check_in
        wait && (monotonic + wait)
      end

      # `delay`, cut short where the early check comes first.
      def within(delay, early_at)
        early_at ? [delay, [early_at - monotonic, 0].max].min : delay
      end

      # Waits for the next check. What was held too long is freed before sleeping: on the way,
      # if the wait ends during this pause, and at once if it is already over (a slow check).
      def pause(seconds)
        left = hold_remaining
        if left > 0 && left < seconds
          wait(left)
          seconds -= left
        end
        Reporter.instance.expire_held if !@answered && hold_remaining.zero?
        wait(seconds)
      end

      def wait(seconds)
        @mutex.synchronize { @wake.wait(@mutex, seconds) unless @stopped }
      end

      # Applies a fetch result `[status, parsed_body]` and returns the seconds until the next check.
      def apply(result)
        status, body = result
        if status == 200 && body.is_a?(Hash) && MODES.include?(body["errors"])
          set_mode(body["errors"].to_sym) if Upstate::Rails.config.errors_mode == :auto
          set_sampling(body)
          set_requests(body)
          Tracing.apply(body["errors"] == "off" ? nil : body["trace"])
          answered!(body["errors"] != "off") if Upstate::Rails.config.errors_mode == :auto
          @failures = 0
          @check_after = clamp_check_after(body["check_after"])
          Settings.jitter(@check_after)
        elsif [401, 403, 404].include?(status)
          set_mode(:off) if Upstate::Rails.config.errors_mode == :auto
          set_sampling({})
          set_requests({})
          Tracing.apply(nil)
          answered!(false) if Upstate::Rails.config.errors_mode == :auto
          @failures = 0
          Settings.jitter(REJECTED_WAIT)
        else
          @failures += 1
          retry_delay
        end
      end

      def retry_delay
        Settings.jitter([RETRY_BASE * (2**[@failures - 1, 10].min), @check_after].min)
      end

      def set_mode(mode)
        previous = @mode
        @mode = mode
        Reporter.instance.discard! if mode == :off && previous != :off
        Reporter.instance.resume! if mode != :off && previous == :off
      end

      def set_requests(body)
        @requests = body["requests"] == true && body["errors"] != "off"
        Requests.instance.clear unless @requests
      end

      def set_sampling(body)
        previous = @sampling
        @sampling = (SAMPLING.include?(body["performance"]) && body["errors"] != "off") ? body["performance"].to_sym : :off
        if @sampling == :off && previous != :off
          Upstate::Rails.detach_performance!
          Performance.instance.discard!
        elsif @sampling != :off && previous == :off
          Upstate::Rails.attach_performance!
          Reporter.instance.start
        end
      end

      def clamp_check_after(value)
        return DEFAULT_CHECK_AFTER unless value.is_a?(Integer)

        value.clamp(MIN_CHECK_AFTER, MAX_CHECK_AFTER)
      end

      # Real transport. Returns [status, parsed_body]. Short timeouts; no keep-alive.
      def fetch
        token = ENV["UPSTATE_HEALTH_TOKEN"].to_s
        return nil if token.empty?

        uri = URI.join(Upstate::Rails.config.url, PATH)
        name = Running.process
        uri.query = URI.encode_www_form(process: name) if name
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = 3
        http.read_timeout = 5
        request = Net::HTTP::Get.new(uri.request_uri)
        request["Authorization"] = "Bearer #{token}"
        request["Accept"] = "application/json"
        request["User-Agent"] = "upstate-rails/#{Upstate::Rails::VERSION}"
        Running.headers.each { |header, value| request[header] = value }
        response = http.request(request)
        parsed = begin
          JSON.parse(response.body.to_s[0, 8192])
        rescue JSON::ParserError
          nil
        end
        [response.code.to_i, parsed]
      end
    end
  end
end
