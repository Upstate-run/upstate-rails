# frozen_string_literal: true

require "json"
require "digest"
require "time"
require "tmpdir"
require "securerandom"
require "active_support"
require "active_support/notifications"
require "active_support/security_utils"
require "rails/railtie"

require_relative "rails/version"

# NOTE: inside this namespace, `Rails` means Upstate::Rails. Use `::Rails` for the framework.
module Upstate
  module Rails
    PATH = "/upstate/health"
    BOOTED_AT = Time.now.utc.freeze

    class << self
      # The per-process action rollup. Replaceable in tests.
      attr_writer :rollup
      attr_accessor :queue_progress

      # The route pattern Rails matched (`/posts/:id`), without the optional format; nil if none.
      def route_pattern(env)
        route = env["action_dispatch.route_uri_pattern"]
        route.sub("(.:format)", "") if route.is_a?(String)
      end

      def rollup
        @rollup ||= ActionRollup.new
      end

      # The per-process job-run rollup (ActiveJob `perform.active_job`). Replaceable in tests.
      attr_writer :job_rollup

      def job_rollup
        @job_rollup ||= ActionRollup.new(kind: :jobs)
      end

      # `rake upstate:verify` turns the exit-time flush off so the check writes nothing.
      def disable_flush!
        @flush_disabled = true
      end

      # `rake upstate:verify` also keeps the error reporter from capturing or starting a thread.
      def verifying!
        @verifying = true
        disable_flush!
      end

      def verifying?
        !!@verifying
      end

      def flush_disabled?
        !!@flush_disabled
      end

      # Settings for the error reporter (`config.upstate` in a Rails app). Off by default.
      def config
        @config ||= Configuration.new
      end

      # Subscribes once to process_action.action_controller.
      def subscribe!
        return if @subscriber

        @subscriber = ActiveSupport::Notifications.subscribe("process_action.action_controller") do |event|
          record_event(event)
        end
        @job_subscriber = ActiveSupport::Notifications.subscribe("perform.active_job") do |event|
          record_job_event(event)
        end
      end

      # Time-breakdown subscribers (SQL, templates, outbound HTTP, request and job starts). They
      # exist only while Upstate's sampling answer for the environment is on, so an app with it off
      # pays nothing per query. Idempotent; never raises.
      PERFORMANCE_LOCK = Mutex.new

      def attach_performance!
        PERFORMANCE_LOCK.synchronize { attach_performance_locked! }
      end

      def attach_performance_locked!
        return if @perf_subscribers

        Performance.install_http!
        notifications = ActiveSupport::Notifications
        @perf_subscribers = [
          notifications.subscribe("start_processing.action_controller") { |*| Performance.start_trace(:request) },
          notifications.subscribe("perform_start.active_job") { |_name, _start, _finish, _id, payload| Performance.start_trace(:job, payload[:job]) },
          notifications.subscribe("sql.active_record") do |event|
            trace = Thread.current[Performance::KEY]
            if trace
              payload = event.payload
              trace.sql(payload[:sql], payload[:binds], event.time, event.duration, Performance.dialect_of(payload[:connection])) unless payload[:cached] || Performance::SKIPPED_SQL.include?(payload[:name])
            end
          rescue StandardError
            nil
          end,
          notifications.subscribe(/\A(render_template|render_partial|render_layout|render_collection)\.action_view\z/, Performance::RenderSubscriber.new)
        ]
      rescue StandardError
        nil
      end

      def detach_performance!
        PERFORMANCE_LOCK.synchronize { detach_performance_locked! }
      end

      def detach_performance_locked!
        Array(@perf_subscribers).each { |sub| ActiveSupport::Notifications.unsubscribe(sub) }
        @perf_subscribers = nil
        Thread.current[Performance::KEY] = nil
      end

      # Request-tracing subscribers (request and job starts, SQL, outbound HTTP). They exist only
      # while Upstate has given this project a trace key, so an app without it pays nothing.
      TRACING_LOCK = Mutex.new

      def attach_tracing!
        TRACING_LOCK.synchronize do
          next if @trace_subscribers

          ::Net::HTTP.prepend(Tracing::NetHTTP) unless ::Net::HTTP.ancestors.include?(Tracing::NetHTTP)
          notifications = ActiveSupport::Notifications
          @trace_subscribers = [
            notifications.subscribe("start_processing.action_controller") { |_name, _start, _finish, _id, payload| Tracing.start_request(payload[:request]) },
            notifications.subscribe("perform_start.active_job") { |_name, _start, _finish, _id, payload| Tracing.start_job(payload[:job]) },
            notifications.subscribe("sql.active_record", Tracing::SqlSubscriber.new)
          ]
        end
      rescue StandardError
        nil
      end

      def detach_tracing!
        TRACING_LOCK.synchronize do
          Array(@trace_subscribers).each { |sub| ActiveSupport::Notifications.unsubscribe(sub) }
          @trace_subscribers = nil
          Thread.current[Tracing::KEY] = nil
          Thread.current[Tracing::ORIGIN] = nil
        end
      end

      # Forces the current request or job to be traced (never removes a trace). True when traced.
      def force_trace! = Tracing.force_trace!

      # The current trace as a small map (request_id, traceparent, tracestate) to store with work
      # that is picked up later, such as an inbox row. {} when nothing is traced.
      def trace_context = Tracing.context

      # Runs the block as a traced job step that continues a context saved by `trace_context`.
      # Returns the block's value. Without a valid context the block simply runs.
      def continue_trace(context, name: "ContinuedTrace", &block) = Tracing.continue(context, name, &block)

      def unsubscribe!
        ActiveSupport::Notifications.unsubscribe(@subscriber) if @subscriber
        ActiveSupport::Notifications.unsubscribe(@job_subscriber) if @job_subscriber
        detach_performance!
        detach_tracing!
        @subscriber = nil
        @job_subscriber = nil
      end

      private

      # One run of an ActiveJob job, by the VM that executed it. Never raises into the job. Only
      # the job class, the duration and whether `perform` raised are kept; arguments, queue names,
      # job ids and exception details are not read. Jobs that are not ActiveJob (a native Sidekiq
      # worker) emit no such event and are not counted.
      def record_job_event(event)
        payload = event.payload
        trace = Performance.take_trace(owner: payload[:job]) # always, so an unnamed job cannot leave its trace behind
        name = payload[:job]&.class&.name
        error = !payload[:exception].nil? || !payload[:exception_object].nil?
        named = !(name.nil? || name.empty?)
        db = view = http = 0.0
        if trace && named
          db, view, http = Performance.instance.finish(trace, name: name, duration_ms: event.duration, error: error,
            request_id: Tracing.current_origin_request_id(Thread.current[Tracing::ORIGIN] || payload[:job]))
        end
        job_rollup.record(name, event.duration, db, error, view_ms: view, http_ms: http) if named
        Tracing.finish_job(payload[:job], name: named ? name : nil, duration_ms: event.duration, error: error,
          error_class: error_class_of(payload), sampled: trace&.sampled)
      rescue StandardError
        nil
      end

      # Never raises into the request. Only the controller#action name, timings and an
      # error flag are kept; params, paths, SQL and exception details are not read.
      def record_event(event)
        payload = event.payload
        error = action_error?(payload)
        name = "#{payload[:controller]}##{payload[:action]}"
        db = payload[:db_runtime]
        view = http = 0.0
        if (trace = Performance.take_trace)
          db, view, http = Performance.instance.finish(trace, name: name, duration_ms: event.duration, status: payload[:status],
            db_ms: payload[:db_runtime], view_ms: payload[:view_runtime], error: error,
            request_id: Tracing.current_origin_request_id(payload[:request] || Thread.current[Tracing::ORIGIN]))
        end
        rollup.record(name, event.duration, db, error, view_ms: view, http_ms: http)
        Tracing.finish_request(name: name, duration_ms: event.duration, error: error, error_class: error_class_of(payload), sampled: trace&.sampled, status: final_status(payload))
      rescue StandardError
        nil
      end

      # The status the client gets: for an exception, the one Rails maps it to (the payload's
      # status can be missing or stale); otherwise the payload's.
      def final_status(payload)
        name = Array(payload[:exception]).first || payload[:exception_object]&.class&.name
        return payload[:status] if name.nil?

        # A template error wraps the real exception; Rails serves the status of the cause.
        cause = payload[:exception_object]
        name = cause.cause.class.name if name == "ActionView::Template::Error" && cause&.cause
        ActionDispatch::ExceptionWrapper.status_code_for_exception(name.to_s)
      rescue StandardError
        payload[:status]
      end

      # The exception's class name only, never its message.
      def error_class_of(payload)
        Array(payload[:exception]).first || payload[:exception_object]&.class&.name
      end

      # An action is an error only when its final status is 5xx. For an exception that is the
      # status Rails maps it to, so a RecordNotFound (404) is not an error, a RuntimeError is.
      def action_error?(payload)
        name = Array(payload[:exception]).first || payload[:exception_object]&.class&.name
        return payload[:status].to_i >= 500 if name.nil?

        ActionDispatch::ExceptionWrapper.status_code_for_exception(name.to_s) >= 500
      rescue StandardError
        true
      end
    end
  end
end

require_relative "rails/configuration"
require_relative "rails/scrubber"
require_relative "rails/reporter"
require_relative "rails/settings"
require_relative "rails/running"
require_relative "rails/errors"
require_relative "rails/job_retries"
require_relative "rails/action_store"
require_relative "rails/action_rollup"
require_relative "rails/performance"
require_relative "rails/requests"
require_relative "rails/tracing"
require_relative "rails/jobs/solid_queue"
require_relative "rails/jobs/sidekiq"
require_relative "rails/jobs/good_job"
require_relative "rails/jobs"
require_relative "rails/recurring/solid_queue_source"
require_relative "rails/recurring"
require_relative "rails/sections"
require_relative "rails/health"
require_relative "rails/endpoint"
require_relative "rails/verify"
require_relative "rails/railtie"
