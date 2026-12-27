# frozen_string_literal: true

module Upstate
  module Rails
    # Settings for the error reporter, reachable as `config.upstate` in a Rails initializer or
    # environment file. Error reporting needs no setting here: Upstate's per-environment Error
    # reporting setting decides, unless you force it on or off.
    class Configuration
      DEFAULT_URL = "https://upstate.cloud"
      TRUTHY = %w[1 true yes on].freeze
      FALSY = %w[0 false no off].freeze

      # The app's own switch for grouped errors and worker job runs. Unset (the default, "auto"):
      # the app asks Upstate and captures only while Error reporting is on for the environment.
      # `true` or UPSTATE_ERRORS=1 forces it on without asking; `false` or UPSTATE_ERRORS=0 keeps
      # it off and never asks. Upstate accepts reports only while its setting is on either way.
      attr_writer :errors
      # Base URL of Upstate. Default: UPSTATE_URL, else https://upstate.cloud.
      attr_writer :url
      # This process's role, for example "web" or "job". Default: UPSTATE_ROLE, else detected.
      attr_writer :role
      # Extra parameter names or patterns to filter from error messages, in addition to
      # Rails.application.config.filter_parameters.
      attr_accessor :filter_parameters
      # Extra exception class names to leave out (client errors that Rails maps to a 4xx status are
      # always left out).
      attr_accessor :ignore_exceptions

      # Raise the share of requests this app traces above the project's rate (0 to 1). It can only
      # add traces, never remove one.
      attr_writer :trace_rate_floor
      # Hosts that may receive the request ID on outbound Net::HTTP calls. Default: none.
      attr_writer :trace_propagate_hosts
      # Name of this app in a followed request. Default: the environment's name in Upstate.
      attr_accessor :trace_service
      # false keeps request tracing off in this app, whatever Upstate says. UPSTATE_TRACE=0 too.
      attr_writer :trace
      # true shows more query text in traces. Upstate's project setting can turn it on too; either
      # one is enough. Literal values are still replaced.
      attr_writer :trace_more_query_text
      # false keeps request numbers out of reports, whatever Upstate says. UPSTATE_REQUESTS=0 too.
      attr_writer :requests

      def initialize
        @trace = nil
        @requests = nil
        @trace_rate_floor = 0.0
        @trace_propagate_hosts = []
        @trace_service = nil
        @errors = nil
        @filter_parameters = []
        @ignore_exceptions = []
      end

      # :on, :off or :auto.
      def errors_mode
        return @errors ? :on : :off unless @errors.nil?

        value = ENV["UPSTATE_ERRORS"].to_s.strip.downcase
        if TRUTHY.include?(value)
          :on
        elsif FALSY.include?(value)
          :off
        else
          :auto
        end
      end

      # true (forced on), false (off) or nil (auto).
      def errors
        {on: true, off: false, auto: nil}.fetch(errors_mode)
      end

      # Forced on, without asking Upstate.
      def errors?
        errors_mode == :on
      end

      def trace_enabled?
        return @trace ? true : false unless @trace.nil?

        !FALSY.include?(ENV["UPSTATE_TRACE"].to_s.strip.downcase)
      end

      def requests_enabled?
        return false if @requests == false

        value = ENV["UPSTATE_REQUESTS"] # read per request: nothing is built when it is unset
        value.nil? || !FALSY.include?(value.strip.downcase)
      end

      def trace_more_query_text?
        @trace_more_query_text == true
      end

      def trace_rate_floor
        floor = @trace_rate_floor
        floor.is_a?(Numeric) ? floor.to_f.clamp(0.0, 1.0) : 0.0
      end

      def trace_propagate_hosts
        Array(@trace_propagate_hosts).filter_map { |h| h.to_s.strip.downcase unless h.to_s.strip.empty? }
      end

      def url
        (@url || ENV["UPSTATE_URL"]).to_s.strip.then { |u| u.empty? ? DEFAULT_URL : u }
      end

      def role
        configured = (@role || ENV["UPSTATE_ROLE"]).to_s.strip
        configured.empty? ? (@detected_role ||= detect_role) : configured.gsub(/[^A-Za-z0-9_.\-]/, "")[0, 40]
      end

      # The role to name this process by when asking Upstate for settings, or nil for a console,
      # a Rake task or a runner: those are not a running part of the app.
      def process_name
        return role unless (@role || ENV["UPSTATE_ROLE"]).to_s.strip.empty?
        return role if role != "web" || defined?(::Rails::Server)
        # A runner script takes over $PROGRAM_NAME, so ask Rails which command is running.
        return nil if defined?(::Rails::Command::RunnerCommand)

        %w[rails rake irb].include?(File.basename($PROGRAM_NAME.to_s)) ? nil : role
      end

      private

      def detect_role
        return "job" if defined?(::Sidekiq) && ::Sidekiq.respond_to?(:server?) && ::Sidekiq.server?
        return "job" if $PROGRAM_NAME.to_s.match?(/sidekiq|good_job|solid_queue|bin\/jobs/)

        "web"
      rescue StandardError
        "web"
      end
    end
  end
end
