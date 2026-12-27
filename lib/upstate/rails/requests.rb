# frozen_string_literal: true

module Upstate
  module Rails
    # Request numbers per minute, sent with the reports the app already pushes: how many requests,
    # how many answered 5xx, and response-time buckets, in total and per route pattern
    # (`GET /posts/:id`). Never a real path, a parameter or a query string.
    #
    # Collected only while Upstate asks for them, which it does for environments that nothing else
    # measures (not Kamal, where kamal-proxy does). Switch it off in the app with
    # `config.upstate.requests = false` or `UPSTATE_REQUESTS=0`.
    #
    # Counting is one short mutex section in the thread serving the request. At most 200 routes
    # are kept per minute (further ones count in the total only), the 30 busiest are sent, and at
    # most 20 minutes are held.
    class Requests
      SCHEMA = 1
      MAX_ROUTES = 200
      MAX_SENT_ROUTES = 30
      MAX_ROUTE_BYTES = 200
      MAX_MINUTES = 15
      RETAIN_MINUTES = 20
      MAX_NAMES = 1000 # remembered method and pattern pairs
      METHODS = %w[GET HEAD POST PUT PATCH DELETE OPTIONS].freeze
      ROUTE = %r{\A[A-Z]+ /[A-Za-z0-9_\-./:*()~]*\z}
      HEALTH = %r{\A(?:/(?:up|health|healthz|healthcheck|ready|readyz|livez|ping|upstate/health)\z|/(?:health|up)/)}i

      # A row is [count, errors, bucket_0 .. bucket_11].
      ROW = 14

      class << self
        def instance
          @instance ||= new
        end

        # Replaces the singleton (tests).
        def reset!
          @instance = nil
        end

        # Whether requests are being counted right now.
        def enabled?
          # Upstate only asks an app that has a token and asked it; the rest is the app's own switches.
          Settings.instance.requests? && Upstate::Rails.config.requests_enabled? &&
            Upstate::Rails.config.errors_mode != :off && !Upstate::Rails.verifying?
        rescue StandardError
          false
        end

        # The clock reading a request starts at, or nil when it is not to be counted.
        def start(path)
          return nil unless enabled? && !HEALTH.match?(path.to_s)

          Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)
        rescue StandardError
          nil
        end

        # The app answered. `generation` is the collector's when the request started and
        # `script_name` the request's before routing. A hijacked connection
        # (a websocket) is not a request with a response time and is left out. Never raises.
        def finish(env, started, generation, script_name, response)
          status, headers = response
          status = status.to_i
          return if status < 200

          # A route that passed the request on leaves its pattern behind.
          passed = headers && (headers["x-cascade"] || headers["X-Cascade"]) == "pass"
          count(env, started, generation, script_name, status >= 500, routed: !passed)
        rescue StandardError
          nil
        end

        # The app raised: an error when Rails answers it with 500 or up. Never raises.
        def failed(env, started, generation, script_name, error)
          name = error.class.name
          # A template error wraps the real exception; Rails serves the status of the cause.
          name = error.cause.class.name if name == "ActionView::Template::Error" && error.cause
          count(env, started, generation, script_name, ActionDispatch::ExceptionWrapper.status_code_for_exception(name.to_s) >= 500)
        rescue StandardError
          nil
        end

        private

        def count(env, started, generation, script_name, error, routed: true)
          duration = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond) - started
          pattern = routed ? Route.of(env, script_name) : nil
          instance.record(env["REQUEST_METHOD"], pattern, duration, error, generation)
          reporter = Reporter.instance
          reporter.ensure_running unless reporter.halted
        end
      end

      # The route pattern a request matched, with the mount point of an engine in front of it.
      module Route
        @mounts = {}.compare_by_identity

        class << self
          # nil when the request matched no route, or one under a mount that cannot be named.
          def of(env, script_name)
            pattern = Upstate::Rails.route_pattern(env)
            return nil unless pattern

            mounted = env["SCRIPT_NAME"].to_s
            before = script_name.to_s
            # Whatever is mounted at "/" leaves "/" for every path, also those it has no route for.
            return nil if pattern == "/" && mounted == before && !["", "/"].include?(env["PATH_INFO"].to_s)

            if mounted != before
              pattern = under_mount(::Rails.application.routes, mounted.byteslice(before.bytesize..).to_s, pattern)
            end
            return pattern unless pattern&.start_with?("(/")

            # An optional scope (`(/:locale)/posts`) still has to read as a path.
            "/(#{pattern[2..]}"
          end

          private

          # Rails does not say which mount it chose, and more than one can match a path (a
          # constraint may have turned the first away). The name is used only when they agree.
          def under_mount(routes, matched, pattern)
            names = mounted_names(routes, matched, pattern)
            names.first if names.uniq.size == 1
          end

          # Every name the declared mounts (engines may nest) allow for `matched`. Only a mount's
          # own declared pattern is used, never the matched path.
          def mounted_names(routes, matched, pattern, depth = 0)
            mounts(routes).flat_map do |mount|
              found = mount.path.to_regexp.match(matched)
              next [] unless found && found.begin(0) == 0

              spec = mount.path.spec.to_s
              app = mount.app.app
              engine = app.respond_to?(:routes) && app.routes.respond_to?(:routes)
              rest = matched.byteslice(found[0].bytesize..)
              if rest.empty?
                next [spec] unless engine

                prefix = spec.chomp("/")
                name = (pattern == "/" && !prefix.empty?) ? prefix : "#{prefix}#{pattern}"
                # An engine with no matching route leaves the mount's own pattern, which may also be
                # one of the engine's routes. Both names are given, so neither is used.
                next (pattern == spec) ? [spec, name] : [name]
              end
              next [] unless engine && depth < 3 && rest.start_with?("/")

              mounted_names(app.routes, rest, pattern, depth + 1).map { |inner| "#{spec.chomp("/")}#{inner}" }
            end
          end

          # The mounts of a route set, found once per drawing of the routes.
          def mounts(set)
            first = set.routes.first
            cached = @mounts[set]
            return cached[1] if cached && cached[0].equal?(first)

            list = set.routes.reject { |r| r.path.anchored }
            @mounts[set] = [first, list]
            list
          end
        end
      end

      # Changes each time what was collected is dropped, so nothing from before comes back.
      attr_reader :generation

      def initialize(clock: -> { Process.clock_gettime(Process::CLOCK_REALTIME, :second) })
        @clock = clock
        @mutex = Mutex.new
        @generation = 0
        reset_state
      end

      # Records one request. `pattern` is a route pattern or nil. A request that was running
      # while collection was dropped or stopped is not recorded. Never raises.
      def record(method, pattern, duration_ms, error, generation = @generation)
        bucket = 2 + ActionRollup.bucket_index(duration_ms)
        @mutex.synchronize do
          reset_state if @pid != Process.pid # forked (Puma cluster, preload_app)
          next unless generation == @generation && Settings.instance.requests?

          minute = @clock.call / 60
          slot = @minutes[minute] || new_minute(minute)
          add(slot[0], bucket, error)
          name = pattern && name_for(method, pattern)
          next unless name

          routes = slot[1]
          row = routes[name] || (routes.size < MAX_ROUTES ? (routes[name] = Array.new(ROW, 0)) : nil)
          add(row, bucket, error) if row
        end
      rescue StandardError
        nil
      end

      # The `requests` section of a report: the closed minutes not yet accepted, as
      # {section:, through:, generation:}, or nil when there is nothing new.
      def section
        generation = nil
        taken = @mutex.synchronize do
          reset_state if @pid != Process.pid
          generation = @generation
          current = @clock.call / 60
          first = [current - MAX_MINUTES, @settled + 1].max
          # A closed minute takes no more requests, so its rows are safe to read outside the lock.
          @minutes.select { |minute, _| minute >= first && minute < current }
        end
        return nil if taken.empty?

        minutes = taken.sort_by(&:first).map { |minute, (total, routes)| wire(minute, total, routes) }
        {section: {"schema" => SCHEMA, "minutes" => minutes}, through: taken.keys.max, generation: generation}
      rescue StandardError
        nil
      end

      # How far the numbers have been accepted, and the batch carrying the next ones, are kept
      # here beside the counters: a reporter thread can die mid-request and be started again,
      # and must not send those minutes under another batch id.

      # Notes that `requests` (as `section` returns it) is being sent as batch `id`.
      def claim(id, requests)
        @mutex.synchronize do
          reset_state if @pid != Process.pid
          @claim = {id: id, requests: requests} if requests[:generation] == @generation
        end
      end

      # The batch sent and never settled, as {id:, requests:}, or nil.
      def claimed
        @mutex.synchronize do
          reset_state if @pid != Process.pid
          @claim
        end
      end

      # The minutes up to `through` are done with: accepted, or given up on.
      def settle(through)
        @mutex.synchronize do
          reset_state if @pid != Process.pid
          @settled = [@settled, through].max
          @claim = nil
        end
      end

      # Drops everything collected.
      def clear
        @mutex.synchronize do
          @generation += 1
          @minutes = {}
          @claim = nil
        end
      end

      def held_minutes = @mutex.synchronize { @minutes.size }

      private

      def reset_state
        @pid = Process.pid
        @minutes = {} # minute => [total row, {route => row}], oldest first
        @names = {}
        @named = 0
        @settled = 0 # the last minute done with
        @claim = nil
      end

      def new_minute(minute)
        @minutes.delete_if { |m, _| m <= minute - RETAIN_MINUTES }
        @minutes.shift while @minutes.size >= RETAIN_MINUTES
        @minutes[minute] = [Array.new(ROW, 0), {}]
      end

      def add(row, bucket, error)
        row[0] += 1
        row[1] += 1 if error
        row[bucket] += 1
      end

      # "GET /posts/:id", remembered so a request builds no string; nil when the contract would
      # refuse it.
      def name_for(method, pattern)
        by_method = (@names[method] ||= {})
        name = by_method[pattern]
        return name || nil unless name.nil?

        if @named >= MAX_NAMES
          @names = {method => (by_method = {})}
          @named = 0
        end
        @named += 1
        full = "#{method} #{pattern}"
        by_method[pattern] = (METHODS.include?(method) && full.bytesize <= MAX_ROUTE_BYTES && ROUTE.match?(full)) ? full.freeze : false
        by_method[pattern] || nil
      end

      def wire(minute, total, routes)
        busiest = routes.sort_by { |name, row| [-row[0], name] }.first(MAX_SENT_ROUTES)
        {"minute" => Time.at(minute * 60).utc.strftime("%Y-%m-%dT%H:%M:00Z")}
          .merge(numbers(total))
          .merge("routes" => busiest.map { |name, row| {"route" => name}.merge(numbers(row)) })
      end

      def numbers(row)
        {"count" => row[0], "errors" => row[1], "duration_buckets" => row[2..]}
      end
    end
  end
end
