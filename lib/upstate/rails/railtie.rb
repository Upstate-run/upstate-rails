# frozen_string_literal: true

module Upstate
  module Rails
    class Railtie < ::Rails::Railtie
      # Error reporting follows the environment's setting in Upstate; config.upstate.errors = true
      # (or UPSTATE_ERRORS=1) forces it on, false (or UPSTATE_ERRORS=0) keeps it off.
      config.upstate = Upstate::Rails.config

      # Always in the stack (one boolean check per request when reporting is off), because the
      # setting may be assigned after this initializer runs. Inside ShowExceptions, so it sees
      # the raw exception.
      initializer "upstate_rails.errors_middleware", before: :build_middleware_stack do |app|
        app.config.middleware.insert_after ActionDispatch::DebugExceptions, Upstate::Rails::Errors::Middleware
      end

      # Prepended (not appended) so a catch-all route in the host app cannot shadow it.
      initializer "upstate_rails.routes" do |app|
        app.routes.prepend do
          get Upstate::Rails::PATH, to: Upstate::Rails::Endpoint.new
        end
      end

      # `?upstate_follow=<token>` is a one-time trace code; Rails' own logs must not print it.
      initializer "upstate_rails.filter_follow_param" do |app|
        app.config.filter_parameters << :upstate_follow
      end

      # The observer calls the container IP over plain HTTP, so Host authorization and
      # force_ssl redirects must not apply to the health path.
      initializer "upstate_rails.exclusions", before: :build_middleware_stack do |app|
        path = Upstate::Rails::PATH
        wrap = lambda do |existing|
          ->(request) { request.path == path || (existing.respond_to?(:call) && existing.call(request)) }
        end

        hosts = (app.config.host_authorization || {}).dup
        hosts[:exclude] = wrap.call(hosts[:exclude])
        app.config.host_authorization = hosts

        ssl = (app.config.ssl_options || {}).dup
        redirect = ssl[:redirect]
        redirect = {} unless redirect.is_a?(Hash)
        ssl[:redirect] = redirect.merge(exclude: wrap.call(redirect[:exclude]))
        app.config.ssl_options = ssl
      end

      # The trace macros exist whether or not tracing is on, so an app can declare them at any
      # time. They add nothing to a request or job until Upstate gives the project a trace key.
      initializer "upstate_rails.tracing_macros" do
        ActiveSupport.on_load(:action_controller) { extend Upstate::Rails::Tracing::ControllerMacro }
        ActiveSupport.on_load(:active_job) do
          extend Upstate::Rails::Tracing::JobMacro
          prepend Upstate::Rails::Tracing::JobMeta
        end
      end

      # Collect action rollups only when the endpoint is switched on.
      config.after_initialize do
        next if ENV["UPSTATE_HEALTH_TOKEN"].to_s.empty?

        Upstate::Rails.subscribe!
        at_exit do
          unless Upstate::Rails.flush_disabled?
            Upstate::Rails.rollup.flush!
            Upstate::Rails.job_rollup.flush!
          end
        end
      end

      # The error reporter. Installs nothing and starts no thread when it is switched off or there
      # is no token. Otherwise it only captures while Upstate has Error reporting on.
      config.after_initialize do
        next unless Upstate::Rails::Errors.possible?

        Upstate::Rails::Settings.instance.ensure_polling

        Upstate::Rails::Errors.install!
        reporter = Upstate::Rails::Reporter.instance
        reporter.start if Upstate::Rails.config.role != "web"
        at_exit { reporter.flush_at_exit unless Upstate::Rails.flush_disabled? }
      end

      # Defined only; nothing runs until someone invokes the task.
      rake_tasks do
        load File.expand_path("../../tasks/upstate.rake", __dir__)
      end

      generators do
        require "generators/upstate/install/install_generator"
      end
    end
  end
end
