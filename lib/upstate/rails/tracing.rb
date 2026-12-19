# frozen_string_literal: true

require "openssl"
require "digest"
require "securerandom"

module Upstate
  module Rails
    # Follow one request across apps and jobs by its request ID (Signals).
    #
    # Every app makes the same keep-or-drop decision for a request ID from the project's key and
    # rate (both come from the settings check), so a kept request is traced in each app it touches.
    # A traced request collects its own steps (the request or job, its queries, its outbound
    # calls) in a small bounded in-memory context, and hands them to the reporter when it ends.
    # A request that is not kept allocates nothing beyond the decision itself.
    #
    # Fail-open: nothing here raises into a request or job. The key is held in memory only.
    module Tracing
      KEY = :upstate_rails_trace_ctx
      ORIGIN = :upstate_rails_trace_origin # the request or job being served, for `force_trace!`
      REQUEST_ID = /\A[A-Za-z0-9._:\-]{1,128}\z/
      TRACEPARENT = /\A00-([0-9a-f]{32})-([0-9a-f]{16})-([0-9a-f]{2})\z/
      HEADER = "x-upstate-trace"
      MAX_STEPS = 1000
      MAX_BUFFER = 2000 # steps waiting for the reporter
      MAX_BATCH_STEPS = 500
      MAX_BATCH_BYTES = 128 * 1024
      MAX_RAW_SQL_BYTES = 1024
      FORCED_PER_MINUTE = 60
      PARTIAL_PER_MINUTE = 30
      SECTION_SCHEMA = 1
      ALL_ZERO_SPAN = "0" * 16
      TWO_53 = 9_007_199_254_740_992.0

      # The project's keys. The inspect output never shows a secret.
      Keys = Struct.new(:rate, :kid, :secret, :previous, :max_steps, :max_age, :more_query_text) do
        def secret_of(kid)
          return secret if kid == self.kid

          previous[kid]
        end

        def inspect = "#<Upstate::Rails::Tracing::Keys kid=#{kid}>"
        alias_method :to_s, :inspect
      end

      @keys = nil
      @pid = Process.pid
      @state_lock = Mutex.new # serialises key changes with attaching and detaching the subscribers
      @generation = 0 # bumped whenever tracing goes off or is discarded; older steps are never sent
      @buffer = []
      @mutex = Mutex.new
      @forced_minute = nil
      @forced_count = 0
      @partial_minute = nil
      @partial_count = 0

      class << self
        attr_reader :keys

        # Changes whenever steps are thrown away (tracing went off, a discard, or this is a forked
        # child), so anything gathered before it is never sent.
        def generation
          fork_check
          @generation
        end

        # A forked worker inherits the parent's queued steps and in-flight contexts: drop them.
        def fork_check
          return if @pid == Process.pid

          @mutex.synchronize do
            next if @pid == Process.pid

            @pid = Process.pid
            @buffer.clear
            @generation += 1
          end
        end

        # Applies the `trace` block of a settings answer (nil switches tracing off). Attaches or
        # detaches the subscribers when tracing turns on or off.
        def apply(block)
          parsed = parse(block)
          @state_lock.synchronize do
            was = !@keys.nil?
            @keys = parsed
            if parsed
              Upstate::Rails.attach_tracing! # idempotent
            else
              Upstate::Rails.detach_tracing!
              discard! if was
            end
          end
        rescue StandardError
          nil
        end

        # True while this process may trace and send steps.
        def enabled?
          !@keys.nil? && Upstate::Rails.config.trace_enabled? && !Upstate::Rails.verifying? && Errors.possible?
        rescue StandardError
          false
        end

        # The request ID as it travels between services: the incoming `X-Request-Id` as sent (Rails'
        # RequestId middleware strips `.` and `:` from it), else the ID Rails generated. An incoming
        # value that is not a usable ID is never traced.
        def request_id_of(env)
          raw = env["HTTP_X_REQUEST_ID"].to_s
          candidate = raw.empty? ? env["action_dispatch.request_id"] : raw
          usable_request_id?(candidate) ? candidate : nil
        end

        # `?upstate_follow=<token>`: the link form of the x-upstate-trace header. Read straight from
        # the query string; never stored, logged or recorded.
        def follow_param(env)
          qs = env["QUERY_STRING"].to_s
          return nil unless qs.include?("upstate_follow=")

          Rack::Utils.parse_query(qs)["upstate_follow"].then { |v| v.is_a?(String) ? v : nil }
        rescue StandardError
          nil
        end

        def usable_request_id?(id) = id.is_a?(String) && id.match?(REQUEST_ID)

        def trace_id(request_id) = Digest::SHA256.hexdigest(request_id)[0, 32]

        def span_id
          id = SecureRandom.hex(8)
          (id == ALL_ZERO_SPAN) ? span_id : id
        end

        # The first 53 bits of HMAC-SHA256(secret, request_id) as a number in [0, 1).
        def position(secret, request_id)
          mac = OpenSSL::HMAC.digest("SHA256", secret, request_id)
          (mac.byteslice(0, 8).unpack1("Q>") >> 11) / TWO_53
        end

        def signature(secret, request_id) = OpenSSL::HMAC.hexdigest("SHA256", secret, request_id)

        # The decision for one request or job: [reason, parent_span_id] or nil (not traced).
        # Reasons: :inherited, :forced (a valid token), :sampled.
        def decide(request_id, traceparent: nil, tracestate: nil, token: nil, keys: @keys)
          return nil if keys.nil? || !usable_request_id?(request_id)

          if (parent = inherited_parent(keys, request_id, traceparent, tracestate))
            return [:inherited, parent]
          end
          return [:forced, nil] if token && valid_token?(keys, token) && forced_budget?

          rate = [keys.rate, Upstate::Rails.config.trace_rate_floor].max
          return [:sampled, nil] if rate > 0 && position(keys.secret, request_id) < rate

          nil
        end

        # A valid signed decision for this request ID: the sender's span id, else nil.
        def inherited_parent(keys, request_id, traceparent, tracestate)
          return nil unless traceparent.is_a?(String) && tracestate.is_a?(String) && traceparent.bytesize <= 64 && tracestate.bytesize <= 1024

          match = TRACEPARENT.match(traceparent)
          return nil unless match && match[3] == "01" && match[2] != ALL_ZERO_SPAN && match[1] == trace_id(request_id)

          member = tracestate.split(",").map(&:strip).find { |m| m.start_with?("upstate=") }
          return nil unless member

          kid, sig = member.delete_prefix("upstate=").split(".", 2)
          secret = kid && keys.secret_of(kid)
          return nil unless secret && sig.is_a?(String) && sig.match?(/\A\h{64}\z/)

          ActiveSupport::SecurityUtils.secure_compare(sig, signature(secret, request_id)) ? match[2] : nil
        end

        # `ft1.<kid>.<exp>.<nonce>.<mac>` checked offline against the known keys.
        def valid_token?(keys, token, now: Time.now.to_i)
          return false unless token.is_a?(String) && token.bytesize <= 256

          parts = token.split(".", -1)
          return false unless parts.size == 5 && parts[0] == "ft1"

          _, kid, exp, nonce, mac = parts
          secret = keys.secret_of(kid)
          return false unless secret && exp.match?(/\A\d{1,12}\z/) && nonce.match?(/\A[A-Za-z0-9_\-]{22}\z/) && mac.match?(/\A\h{64}\z/)

          exp = exp.to_i
          return false unless exp >= now - 60 && exp <= now + keys.max_age + 60

          ActiveSupport::SecurityUtils.secure_compare(mac, signature(secret, "force-trace\n#{kid}\n#{exp}\n#{nonce}"))
        rescue StandardError
          false
        end

        # At most FORCED_PER_MINUTE requests a minute are traced because of a token.
        def forced_budget?
          minute = Time.now.to_i / 60
          @mutex.synchronize do
            if @forced_minute != minute
              @forced_minute = minute
              @forced_count = 0
            end
            (@forced_count += 1) <= FORCED_PER_MINUTE
          end
        end

        # --- request and job hooks -------------------------------------------------------

        # `start_processing.action_controller`. Decides, once, whether this request is traced.
        def start_request(request)
          Thread.current[KEY] = nil
          Thread.current[ORIGIN] = request
          keys = @keys
          return unless keys && enabled_here?

          env = request.env
          rid = request_id_of(env)
          decision = decide(rid, traceparent: env["HTTP_TRACEPARENT"], tracestate: env["HTTP_TRACESTATE"], token: env["HTTP_X_UPSTATE_TRACE"] || follow_param(env), keys: keys)
          Thread.current[KEY] = Context.new(rid, decision[0], decision[1], keys) if decision
        rescue StandardError
          nil
        end

        # `perform_start.active_job`. A job inside a request or another job (run inline) belongs
        # to that one.
        def start_job(job)
          if Thread.current[ORIGIN]
            force_trace! if job.class.respond_to?(:upstate_trace_forced?) && job.class.upstate_trace_forced?
            return
          end

          Thread.current[ORIGIN] = job
          keys = @keys
          return unless keys && enabled_here?

          meta = job.instance_variable_get(:@upstate_trace_meta)
          meta = nil unless meta.is_a?(Hash)
          rid = meta && meta["request_id"]
          decision = decide(rid, traceparent: meta && meta["traceparent"], tracestate: meta && meta["tracestate"], keys: keys)
          if decision.nil? && job.class.respond_to?(:upstate_trace_forced?) && job.class.upstate_trace_forced?
            rid = job_request_id(job)
            decision = [:forced, nil] if usable_request_id?(rid)
          end
          return unless decision

          Thread.current[KEY] = Context.new(rid, decision[0], decision[1], keys)
          job.instance_variable_set(:@upstate_trace_rid, rid) # error capture runs after the context is gone
        rescue StandardError
          nil
        end

        # Forces the current request or job to be traced. It can only add a trace, never remove
        # one. True when the request or job is (now) traced.
        def force_trace!
          if (existing = Thread.current[KEY])
            existing.force! # a forced trace is never dropped as a sampled 404
            return true
          end

          keys = @keys
          origin = Thread.current[ORIGIN]
          return false unless keys && origin && enabled_here?

          rid = origin_request_id(origin)
          return false unless usable_request_id?(rid)

          Thread.current[KEY] = Context.new(rid, :forced, nil, keys)
          origin.instance_variable_set(:@upstate_trace_rid, rid) unless origin.respond_to?(:env)
          true
        rescue StandardError
          false
        end

        def current = Thread.current[KEY]

        # A context from before tracing was switched off (and on again) no longer speaks for the key.
        def live?(ctx) = ctx.generation == generation && enabled?

        def current_request_id = Thread.current[KEY]&.request_id

        # The end of a request (`process_action.action_controller`). A traced request sends its
        # steps; an untraced one that was slow-sampled or failed sends one partial step.
        # `status` is the final response status. A request traced only by the random rate that ends
        # in 404 sends nothing (bot traffic); forced and inherited traces are always sent.
        def finish_request(name:, duration_ms:, error:, error_class:, sampled:, status: nil)
          ctx = Thread.current[KEY]
          origin = Thread.current[ORIGIN]
          Thread.current[KEY] = nil
          Thread.current[ORIGIN] = nil
          status = Integer(status, exception: false) if status
          if ctx
            emit(ctx, :request, name, duration_ms, error, error_class, status) unless ctx.reason == :sampled && status == 404
          elsif origin && (error || sampled)
            partial(origin_request_id(origin), :request, name, duration_ms, error, error_class, status)
          end
        rescue StandardError
          nil
        end

        # The end of a job (`perform.active_job`).
        def finish_job(job, name:, duration_ms:, error:, error_class:, sampled:)
          return unless Thread.current[ORIGIN].equal?(job)

          ctx = Thread.current[KEY]
          Thread.current[KEY] = nil
          Thread.current[ORIGIN] = nil
          return unless name

          if ctx
            emit(ctx, :job, name, duration_ms, error, error_class)
          elsif error || sampled
            partial(origin_request_id(job), :job, name, duration_ms, error, error_class)
          end
        rescue StandardError
          nil
        end

        # The request ID of the request or job being served (nil when it has none).
        def origin_request_id(origin)
          if origin.respond_to?(:env)
            request_id_of(origin.env)
          else
            meta = origin.instance_variable_get(:@upstate_trace_meta)
            rid = meta.is_a?(Hash) ? meta["request_id"] : nil
            usable_request_id?(rid) ? rid : job_request_id(origin)
          end
        end

        # The request ID of the request or job being served, for a slow-request sample; nil when
        # there is none or it is not usable.
        # Works with or without tracing configured: the active trace context's ID wins (a forced
        # job trace uses the job's own ID, whatever inherited metadata says), else the request or
        # job itself.
        def current_origin_request_id(origin = Thread.current[ORIGIN])
          rid = Thread.current[KEY]&.request_id
          rid = origin_request_id(origin) if !usable_request_id?(rid) && origin
          usable_request_id?(rid) ? rid : nil
        rescue StandardError
          nil
        end

        def job_request_id(job) = job.respond_to?(:job_id) ? job.job_id.to_s : nil

        # --- steps ---------------------------------------------------------------------

        def clean_name(name) = Scrubber.job_name(name) || Scrubber.short(name.to_s, 200)

        def iso(time) = time.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")

        def emit(ctx, kind, name, duration_ms, error, error_class, status = nil)
          return unless enabled? && ctx.generation == generation

          now = Time.now
          mono = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          steps = []
          root = step(ctx, ctx.span_id, ctx.parent_span_id, kind, clean_name(name), now - duration_ms / 1000.0, duration_ms, error, error_class)
          root["dropped"] = ctx.dropped
          root["status"] = status if status
          steps << root
          ctx.steps.sort_by { |s| s[4] }.each do |prio, skind, sname, dialect, start, ms, span, eclass|
            withheld = shown_more = nil
            text = case skind
            when :query
              text, withheld, shown_more = Performance.step_text(sname, dialect, query_rule)
              text
            else Scrubber.short(Performance.http_name(*sname.to_s.split(" ", 2)), 200)
            end
            built = step(ctx, span || span_id, ctx.span_id, skind, text, now - (mono - start), ms, prio >= 3, eclass)
            built["withheld"] = withheld if withheld
            built["shown_more"] = shown_more.to_s if shown_more
            steps << built
          end
          push(steps, ctx.generation)
        end

        # nil (the default rule), :app or :project: which switch turned on the looser query rule.
        def query_rule
          return :app if Upstate::Rails.config.trace_more_query_text?

          :project if keys&.more_query_text
        end

        def step(ctx, span, parent, kind, name, at, ms, error, error_class)
          h = {"request_id" => ctx.request_id, "trace_id" => ctx.trace_id, "span_id" => span}
          h["parent_span_id"] = parent if parent
          h["kind"] = kind.to_s
          h["name"] = name
          h["at"] = iso(at)
          h["duration_ms"] = ms.to_f.clamp(0.0, 3_600_000.0).round(1)
          h["error"] = error ? true : false
          h["error_class"] = Scrubber.short(error_class.to_s, 200) if error && error_class && !error_class.to_s.empty?
          h["journey"] = "full"
          h["service"] = Upstate::Rails.config.trace_service if Upstate::Rails.config.trace_service
          h
        end

        # One slow or failed step of a request that was not traced.
        def partial(request_id, kind, name, duration_ms, error, error_class, status = nil)
          generation = self.generation
          return unless enabled? && usable_request_id?(request_id) && partial_budget?

          clean = clean_name(name)
          now = Time.now
          h = {"request_id" => request_id, "span_id" => span_id, "kind" => kind.to_s, "name" => clean,
               "at" => iso(now - duration_ms / 1000.0), "duration_ms" => duration_ms.to_f.clamp(0.0, 3_600_000.0).round(1),
               "error" => error ? true : false, "journey" => "partial", "dropped" => 0}
          h["error_class"] = Scrubber.short(error_class.to_s, 200) if error && error_class && !error_class.to_s.empty?
          h["status"] = status if status
          h["service"] = Upstate::Rails.config.trace_service if Upstate::Rails.config.trace_service
          push([h], generation)
        end

        def partial_budget?
          minute = Time.now.to_i / 60
          @mutex.synchronize do
            if @partial_minute != minute
              @partial_minute = minute
              @partial_count = 0
            end
            (@partial_count += 1) <= PARTIAL_PER_MINUTE
          end
        end

        def push(steps, generation)
          fork_check
          @mutex.synchronize do
            return if generation != @generation

            @buffer.concat(steps)
            @buffer.shift(@buffer.size - MAX_BUFFER) if @buffer.size > MAX_BUFFER
          end
          Reporter.instance.ensure_running
        end

        # The `trace` section for the next batch (up to 500 steps and 128 KiB), or nil. The steps
        # leave the buffer; the reporter keeps them with the batch until it is delivered.
        def take_section
          fork_check
          return nil unless enabled?

          steps = @mutex.synchronize do
            taken = []
            bytes = 0
            while (s = @buffer.first) && taken.size < MAX_BATCH_STEPS
              size = JSON.generate(s).bytesize + 1
              break if bytes + size > MAX_BATCH_BYTES - 64 && !taken.empty?

              bytes += size
              taken << @buffer.shift
            end
            taken
          end
          steps.empty? ? nil : {"schema" => SECTION_SCHEMA, "steps" => steps}
        rescue StandardError
          nil
        end

        def pending?
          fork_check
          @mutex.synchronize { !@buffer.empty? }
        end

        def discard!
          @mutex.synchronize do
            @generation += 1
            @buffer.clear
          end
          true
        end

        # --- outbound ------------------------------------------------------------------

        def allowed_host?(host)
          hosts = Upstate::Rails.config.trace_propagate_hosts
          return false if hosts.empty?

          h = host.to_s.downcase
          hosts.any? { |allowed| allowed == h }
        end

        # `X-Request-Id`, `traceparent` and `tracestate` for a call to an allowlisted host.
        def inject(request, ctx, span)
          keys = @keys or return
          return unless live?(ctx)

          request["X-Request-Id"] = ctx.request_id
          request["traceparent"] = "00-#{ctx.trace_id}-#{span}-01"
          request["tracestate"] = tracestate_for(keys, ctx.request_id, request["tracestate"])
        end

        TRACE_HEADERS = %w[x-request-id traceparent tracestate x-upstate-trace].freeze

        # The request's own values for the headers a call may change, so they can be put back and
        # a request object reused for another host never carries ours.
        def snapshot_headers(request) = TRACE_HEADERS.to_h { |name| [name, request.get_fields(name)&.dup] }

        def restore_headers(request, saved)
          saved.each do |name, values|
            request.delete(name)
            values&.each { |v| request.add_field(name, v) }
          end
        end

        def tracestate_for(keys, request_id, existing = nil)
          others = existing.to_s.split(",").map(&:strip).reject { |m| m.empty? || m.start_with?("upstate=") }
          ["upstate=#{keys.kid}.#{signature(keys.secret, request_id)}", *others].first(32).join(",")
        end

        # The current trace as a small JSON-safe map to store with a piece of work, or {} when
        # nothing is traced. It holds no secret.
        def context
          ctx = Thread.current[KEY]
          (ctx && job_meta(ctx)) || {}
        rescue StandardError
          {}
        end

        # Runs the block as a traced `job` step that continues a stored context. Without a valid
        # context (or with tracing off) the block just runs. Always restores what was current.
        def continue(stored, name)
          ctx = begin
            continued_context(stored)
          rescue StandardError
            nil
          end
          return yield unless ctx

          saved_ctx = Thread.current[KEY]
          saved_origin = Thread.current[ORIGIN]
          Thread.current[KEY] = ctx
          Thread.current[ORIGIN] = Object.new if saved_origin.nil? # inline jobs belong to this trace
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          error = nil
          begin
            yield
          rescue Exception => e # rubocop:disable Lint/RescueException
            error = e
            raise
          ensure
            Thread.current[KEY] = saved_ctx
            Thread.current[ORIGIN] = saved_origin
            begin
              emit(ctx, :job, name.to_s, (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0, !error.nil?, error&.class&.name)
            rescue StandardError
              nil
            end
          end
        end

        def continued_context(stored)
          stored = stored["upstate_trace"] || stored[:upstate_trace] || stored if stored.is_a?(Hash)
          return nil unless stored.is_a?(Hash)

          keys = @keys
          return nil unless keys && enabled_here?

          get = ->(k) { stored[k] || stored[k.to_sym] }
          rid = get.call("request_id")
          decision = decide(rid, traceparent: get.call("traceparent"), tracestate: get.call("tracestate"), keys: keys)
          return nil unless decision && decision[0] == :inherited

          Context.new(rid, :inherited, decision[1], keys)
        end

        # What an enqueued job carries so the worker can join the trace.
        def job_meta(ctx)
          keys = @keys or return nil
          return nil unless live?(ctx)

          {"request_id" => ctx.request_id, "traceparent" => "00-#{ctx.trace_id}-#{ctx.span_id}-01",
           "tracestate" => "upstate=#{keys.kid}.#{signature(keys.secret, ctx.request_id)}"}
        end

        private

        def enabled_here?
          Settings.instance.ensure_polling
          Upstate::Rails.config.trace_enabled? && !Upstate::Rails.verifying? && Errors.possible?
        rescue StandardError
          false
        end

        def parse(block)
          return nil unless block.is_a?(Hash)

          kid = block["kid"]
          secret = block["secret"]
          return nil unless valid_key?(kid, secret)

          rate = block["rate"]
          rate = (rate.is_a?(Numeric) && rate >= 0 && rate <= 1) ? rate.to_f : 0.0
          previous = {}
          Array(block["previous"]).first(1).each do |entry|
            previous[entry["kid"]] = entry["secret"] if entry.is_a?(Hash) && valid_key?(entry["kid"], entry["secret"])
          end
          Keys.new(rate, kid, secret.dup.freeze, previous.freeze, integer(block["max_steps"], 1, MAX_STEPS, MAX_STEPS), integer(block["force_token_max_age"], 60, 3600, 3600), block["more_query_text"] == true).freeze
        end

        def valid_key?(kid, secret)
          kid.is_a?(String) && kid.match?(/\A[A-Za-z0-9_\-]{1,32}\z/) && secret.is_a?(String) && secret.bytesize.between?(16, 256)
        end

        def integer(value, min, max, default)
          value.is_a?(Integer) ? value.clamp(min, max) : default
        end
      end

      # One traced request's or job's steps while it runs. Bounded: at most `max_steps - 1`
      # children are held; past that the least useful (not an error, an outbound call before a
      # query, then the shortest) is replaced and the loss counted. Not shared between threads.
      class Context
        attr_reader :request_id, :span_id, :parent_span_id, :reason, :steps, :dropped, :trace_id, :generation
        attr_accessor :in_http

        # Forcing upgrades a sampled trace; an inherited one stays inherited.
        def force!
          @reason = :forced if @reason == :sampled
        end

        def initialize(request_id, reason, parent_span_id, keys)
          @request_id = request_id
          @reason = reason
          @parent_span_id = parent_span_id
          @span_id = Tracing.span_id
          @trace_id = Tracing.trace_id(request_id)
          @generation = Tracing.generation
          @cap = keys.max_steps - 1
          @steps = []
          @dropped = 0
          @in_http = false
          @sql_t0 = nil
        end

        def sql_start
          @sql_t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        def sql_finish(sql, dialect, error_class = nil)
          t0 = @sql_t0 or return
          @sql_t0 = nil
          return unless sql.is_a?(String)

          dialect = Performance.checked_dialect(sql, dialect)
          sql = sql.byteslice(0, MAX_RAW_SQL_BYTES).scrub("") if sql.bytesize > MAX_RAW_SQL_BYTES
          ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0
          add(error_class ? 3 : 1, :query, sql, dialect, t0, ms, nil, error_class)
        end

        def http(name, start, ms, span, error_class)
          add(error_class ? 3 : 2, :http_out, name, nil, start, ms, span, error_class)
        end

        private

        # entry: [priority, kind, name, dialect, start, ms, span, error_class]
        def add(priority, kind, name, dialect, start, ms, span, error_class)
          entry = [priority, kind, name, dialect, start, ms, span, error_class]
          if @cap <= 0
            @dropped += 1
            return
          end
          if @steps.size < @cap
            @steps << entry
            return
          end
          @dropped += 1
          victim = @steps.each_index.min_by { |i| [@steps[i][0], @steps[i][5]] }
          held = @steps[victim]
          @steps[victim] = entry if priority > held[0] || (priority == held[0] && ms > held[5])
        end
      end

      # Receives `sql.active_record` without building an event object: an untraced request costs
      # one thread-local read per query.
      class SqlSubscriber
        def start(_name, _id, _payload)
          Thread.current[KEY]&.sql_start
        rescue StandardError
          nil
        end

        def finish(_name, _id, payload)
          ctx = Thread.current[KEY] or return
          ctx.sql_finish(payload[:sql], Performance.dialect_of(payload[:connection]), Array(payload[:exception]).first&.to_s) unless payload[:cached] || Performance::SKIPPED_SQL.include?(payload[:name])
        rescue StandardError
          nil
        end
      end

      # Times outbound `Net::HTTP` calls of a traced request, and adds the request ID headers on
      # calls to allowlisted hosts only.
      module NetHTTP
        def request(*args, &block)
          ctx = Thread.current[KEY]
          return super if ctx.nil? || ctx.in_http

          req = args.first
          generic = req.is_a?(::Net::HTTPGenericRequest)
          verb = generic ? req.method.to_s : "HTTP"
          span = Tracing.span_id
          saved = Tracing.snapshot_headers(req) if generic
          if generic
            req.delete("x-upstate-trace")
            Tracing.inject(req, ctx, span) if Tracing.allowed_host?(address)
          end
          ctx.in_http = true
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          error_class = nil
          begin
            response = super
            error_class = "HTTPServerError" if response.is_a?(::Net::HTTPServerError)
            response
          rescue Exception => e # rubocop:disable Lint/RescueException
            error_class = e.class.name || "Exception"
            raise
          ensure
            Tracing.restore_headers(req, saved) if saved
            ctx.in_http = false
            ctx.http(Performance.http_name(verb, address), start, (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0, span, error_class)
          end
        end
      end

      # Adds the trace to a job's serialised form when a traced request enqueues it, and reads it
      # back in the worker. It sits next to the job's arguments, never inside them.
      module JobMeta
        def serialize
          data = super
          begin
            ctx = Thread.current[KEY]
            if ctx && (meta = Tracing.job_meta(ctx))
              data = data.merge("upstate_trace" => meta)
            end
          rescue StandardError
            nil
          end
          data
        end

        def deserialize(job_data)
          @upstate_trace_meta = job_data["upstate_trace"] if job_data.is_a?(Hash)
          super
        end
      end

      # `upstate_trace only: [:create]` in a controller: those actions are always traced.
      module ControllerMacro
        def upstate_trace(only: nil, except: nil)
          before_action({only: only, except: except}.compact) { Upstate::Rails.force_trace! }
        end
      end

      # `upstate_trace` in a job class: every run of it is traced.
      module JobMacro
        def upstate_trace(enabled = true)
          @upstate_trace_forced = enabled ? true : false
        end

        def upstate_trace_forced?
          return @upstate_trace_forced unless @upstate_trace_forced.nil?

          superclass.respond_to?(:upstate_trace_forced?) ? superclass.upstate_trace_forced? : false
        end
      end
    end
  end
end
