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
    # * The answer starts as `:off`. A background thread asks shortly after boot and then every
    #   `check_after` seconds (plus or minus 10%); a request or job never waits for it.
    # * Nothing is captured, queued or sent while the last answer is `:off`.
    # * A failed check (network error, 5xx, 429, an unreadable answer) keeps the last answer and
    #   retries after 60 seconds, doubling up to `check_after`.
    # * 401, 403 and 404 (an older Upstate without this endpoint, or a token it does not know yet)
    #   leave the answer `:off` and ask again after 15 minutes.
    # * A push answered 403 `reporting_disabled` turns the answer off until the next check.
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

      def initialize(fetcher: nil, thread: true, first_check: FIRST_CHECK)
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

      # Makes sure the background check is running in this process (a forked Puma or job worker
      # inherits no thread; the last answer is kept meanwhile). Cheap when it is.
      def ensure_polling
        ensure_thread
        nil
      rescue StandardError
        nil
      end

      # Turns the answer off until the next check (a push answered `reporting_disabled`).
      def turn_off!
        @mode = :off
        @sampling = :off
        Upstate::Rails.detach_performance!
        Performance.instance.discard!
        Tracing.apply(nil)
        Reporter.instance.discard!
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
        @failures = 0
        @check_after = DEFAULT_CHECK_AFTER
        @thread = nil
        @stopped = false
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
        wait(@first_check)
        until @stopped
          # `upstate:verify` asks nothing, even if the app booted this thread first. An app that
          # forces errors on still asks, for the sampling level only; one that turns it off never does.
          asking = Upstate::Rails.config.errors_mode != :off && !Upstate::Rails.verifying? && !Settings.verify_task?
          delay = asking ? check! : nil
          wait(delay || Settings.jitter(@check_after))
        end
      rescue StandardError
        nil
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
          Tracing.apply(body["errors"] == "off" ? nil : body["trace"])
          @failures = 0
          @check_after = clamp_check_after(body["check_after"])
          Settings.jitter(@check_after)
        elsif [401, 403, 404].include?(status)
          set_mode(:off) if Upstate::Rails.config.errors_mode == :auto
          set_sampling({})
          Tracing.apply(nil)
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
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = 3
        http.read_timeout = 5
        request = Net::HTTP::Get.new(uri.request_uri)
        request["Authorization"] = "Bearer #{token}"
        request["Accept"] = "application/json"
        request["User-Agent"] = "upstate-rails/#{Upstate::Rails::VERSION}"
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
