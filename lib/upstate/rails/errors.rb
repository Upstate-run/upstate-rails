# frozen_string_literal: true

module Upstate
  module Rails
    # Captures unhandled errors (requests and jobs) and hands scrubbed items to the Reporter.
    # Nothing here raises into the app, and nothing is captured unless error reporting is on
    # (`enabled?`) or, just after boot, not yet known (`holding?`).
    module Errors
      MAX_CONTEXT_BYTES = 2048

      class Subscriber
        # ActiveSupport::ErrorReporter subscriber. Unhandled errors always count; handled ones
        # only when reported with severity :error.
        def report(error, handled:, severity:, context:, source: nil, **)
          return if handled && severity.to_s != "error"

          kind = source.to_s.include?("job") ? "job" : (Upstate::Rails.config.role == "web" ? "request" : "job")
          Errors.capture(error, kind: kind)
        rescue StandardError
          nil
        end
      end

      # Rack middleware: sees exceptions the app raises before ShowExceptions turns them into a
      # response, records them and re-raises untouched. Also counts the request while Upstate asks
      # for request numbers; the response and its body are passed on as they are.
      class Middleware
        def initialize(app)
          @app = app
        end

        def call(env)
          # A forked web worker inherits no settings thread: restart it from the request path.
          Settings.instance.ensure_polling if Errors.possible?
          Running.served!
          script_name = env["SCRIPT_NAME"] # routing to a mount changes it
          started = Requests.start(env["PATH_INFO"])
          generation = Requests.instance.generation if started
          response = @app.call(env)
          Requests.finish(env, started, generation, script_name, response) if started
          response
        rescue Exception => e # rubocop:disable Lint/RescueException
          Requests.failed(env, started, generation, script_name, e) if started
          Errors.capture(e, kind: "request", env: env) if Errors.capturable?
          raise
        end
      end

      @seen = ObjectSpace::WeakMap.new
      @mutex = Mutex.new

      class << self
        # Whether anything may be captured, queued or sent right now: a health token is present
        # and either the switch is forced on, or it is unset (auto) and Upstate last said Error
        # reporting is on for this environment.
        def enabled?
          return false if Upstate::Rails.verifying? || !possible?

          case Upstate::Rails.config.errors_mode
          when :on then true
          when :auto then Settings.instance.active?
          else false
          end
        end

        # Auto, and Upstate has not answered yet: an error is built and held, and nothing is sent.
        def holding?
          auto? && Settings.instance.hold_remaining > 0
        end

        # Whether an error is worth building.
        def capturable?
          enabled? || holding?
        end

        # Unset switch with a token: the app follows Upstate's setting.
        def auto?
          possible? && Upstate::Rails.config.errors_mode == :auto
        end

        # Whether reporting could ever turn on: not switched off and a token is present.
        def possible?
          !Upstate::Rails.verifying? && Upstate::Rails.config.errors_mode != :off && !ENV["UPSTATE_HEALTH_TOKEN"].to_s.empty?
        end

        # Installs the subscribers once. Called after initialization unless reporting is off.
        # Each subscriber checks `enabled?` per event, so nothing is captured while Upstate says off.
        def install!
          return if @installed || !possible?

          @installed = true
          ::Rails.error.subscribe(Subscriber.new) if ::Rails.respond_to?(:error)
          ActiveSupport.on_load(:active_job) { prepend Upstate::Rails::JobRetries::JobMeta }
          %w[enqueue_retry retry_stopped discard].each do |name|
            ActiveSupport::Notifications.subscribe("#{name}.active_job") do |event|
              payload = event.payload
              next unless payload[:error]

              capture(payload[:error], kind: "job", job: payload[:job], counted: true, wait: payload[:wait])
              JobRetries.giving_up(payload[:job], payload[:error]) unless name == "enqueue_retry"
            rescue StandardError
              nil
            end
          end
          # Queue wait is measured when the job starts, not when it fails.
          ActiveSupport::Notifications.subscribe("perform_start.active_job") do |event|
            note_start(event.payload[:job])
          rescue StandardError
            nil
          end
          ActiveSupport::Notifications.subscribe("perform.active_job") do |event|
            payload = event.payload
            error = payload[:exception_object]
            capture(error, kind: "job", job: payload[:job]) if error
            JobRetries.performed(payload[:job], payload) if payload[:job]
            # A forked worker inherits no thread: (re)start it from the job path.
            Reporter.instance.start if Upstate::Rails.config.role != "web"
            Settings.instance.ensure_polling if possible?
          rescue StandardError
            nil
          end
        end

        # Returns true when an item was queued. Never raises.
        def capture(error, kind:, env: nil, job: nil, counted: false, wait: nil)
          generation = Reporter.instance.generation
          on = enabled?
          return false unless (on || holding?) && error.is_a?(Exception)
          return false if ignored?(error)
          return false if Reporter.instance.paused?
          return false unless first_sighting?(error)

          item = build(error, kind, env, job, counted: counted, wait: wait)
          return Reporter.instance.enqueue(item, generation: generation) if on
          return false unless Reporter.instance.hold(item) == :answered

          # The answer arrived while the item was being built. The generation is read before
          # the recheck, so an `off` that follows the recheck refuses the item.
          generation = Reporter.instance.generation
          enabled? && Reporter.instance.enqueue(item, generation: generation)
        rescue StandardError
          false
        end

        def ignored?(error)
          names = Array(Upstate::Rails.config.ignore_exceptions).map(&:to_s)
          return true if names.include?(error.class.name)

          status = ActionDispatch::ExceptionWrapper.status_code_for_exception(error.class.name)
          status < 500
        rescue StandardError
          false
        end

        def build(error, kind, env, job, counted: false, wait: nil)
          item = {
            "kind" => kind,
            "class" => Scrubber.short(error.class.name || "Exception"),
            "message" => Scrubber.message(error.message),
            "at" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "frames" => Scrubber.frames(error)
          }
          context = job ? job_context(job).merge(JobRetries.context(job, counted: counted, wait: wait)) : request_context(env, error)
          context = trim_context(context)
          item["context"] = context unless context.empty?
          item
        end

        def request_context(env, error)
          return {} unless env

          request = ActionDispatch::Request.new(env)
          ctx = {}
          route = Upstate::Rails.route_pattern(env)
          ctx["route"] = Scrubber.short(route) if route
          ctx["method"] = request.request_method.to_s[0, 10]
          ctx["status"] = ActionDispatch::ExceptionWrapper.status_code_for_exception(error.class.name)
          ua = Scrubber.user_agent_class(env["HTTP_USER_AGENT"])
          ctx["user_agent_class"] = ua if ua
          instance = env["action_controller.instance"]
          if instance
            ctx["controller_action"] = Scrubber.short("#{instance.class.name}##{instance.action_name}")
          end
          rid = Tracing.request_id_of(env)
          ctx["request_id"] = rid if rid
          ctx
        rescue StandardError
          {}
        end

        # Job context: the job class as `worker`, and how long it waited. `JobRetries` adds the
        # run. Never arguments or queue names.
        def job_context(job)
          ctx = {}
          worker = Scrubber.job_name(job.class.name)
          ctx["worker"] = worker if worker
          waited = job.instance_variable_get(:@upstate_queue_wait_ms)
          ctx["queue_wait_ms"] = waited if waited.is_a?(Integer)
          rid = job.instance_variable_get(:@upstate_trace_rid) || Tracing.current_request_id
          ctx["request_id"] = rid if Tracing.usable_request_id?(rid)
          ctx
        rescue StandardError
          {}
        end

        # Records how long a job waited, once, when it starts executing.
        def note_start(job)
          return unless job && job.respond_to?(:enqueued_at) && job.enqueued_at

          at = job.enqueued_at
          # Rails 7.1 gives an ISO 8601 string, Rails 8 a Time.
          at = Time.iso8601(at) if at.is_a?(String)
          waited = ((Time.now.utc - at) * 1000).round
          job.instance_variable_set(:@upstate_queue_wait_ms, waited) if waited >= 0
        rescue StandardError
          nil
        end

        def trim_context(ctx)
          ctx = ctx.reject { |_, v| v.nil? }
          ctx.delete("request_id") while JSON.generate(ctx).bytesize > MAX_CONTEXT_BYTES && ctx.key?("request_id")
          JSON.generate(ctx).bytesize > MAX_CONTEXT_BYTES ? {} : ctx
        end

        # The same exception object is seen by the middleware, the job notifications and the
        # Rails.error subscriber; report it once, from whichever sees it first.
        def first_sighting?(error)
          @mutex.synchronize do
            return false if @seen.key?(error)

            @seen[error] = true
          end
        end

        def reset_for_tests!
          @seen = ObjectSpace::WeakMap.new
        end
      end
    end
  end
end
