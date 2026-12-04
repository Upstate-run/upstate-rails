# frozen_string_literal: true

module Upstate
  module Rails
    # Settings for the error reporter, reachable as `config.upstate` in a Rails initializer or
    # environment file. Everything is off by default.
    class Configuration
      DEFAULT_URL = "https://upstate.cloud"
      TRUTHY = %w[1 true yes on].freeze

      # Send grouped errors and worker job runs to Upstate. Default: UPSTATE_ERRORS=1.
      # The environment's Error reporting setting in Upstate must also be on.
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

      def errors
        return @errors unless @errors.nil?

        TRUTHY.include?(ENV["UPSTATE_ERRORS"].to_s.strip.downcase)
      end

      def errors?
        !!errors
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
