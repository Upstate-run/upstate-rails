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

      def unsubscribe!
        ActiveSupport::Notifications.unsubscribe(@subscriber) if @subscriber
        ActiveSupport::Notifications.unsubscribe(@job_subscriber) if @job_subscriber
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
        name = payload[:job]&.class&.name
        return if name.nil? || name.empty?

        error = !payload[:exception].nil? || !payload[:exception_object].nil?
        job_rollup.record(name, event.duration, 0, error)
      rescue StandardError
        nil
      end

      # Never raises into the request. Only the controller#action name, timings and an
      # error flag are kept; params, paths, SQL and exception details are not read.
      def record_event(event)
        payload = event.payload
        error = action_error?(payload)
        rollup.record("#{payload[:controller]}##{payload[:action]}", event.duration, payload[:db_runtime], error)
      rescue StandardError
        nil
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
require_relative "rails/errors"
require_relative "rails/action_store"
require_relative "rails/action_rollup"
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
