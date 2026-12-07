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

      def initialize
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

      def url
        (@url || ENV["UPSTATE_URL"]).to_s.strip.then { |u| u.empty? ? DEFAULT_URL : u }
      end

      def role
        configured = (@role || ENV["UPSTATE_ROLE"]).to_s.strip
        configured.empty? ? (@detected_role ||= detect_role) : configured.gsub(/[^A-Za-z0-9_.\-]/, "")[0, 40]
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
