# frozen_string_literal: true

require "active_support/fork_tracker"

module Upstate
  module Rails
    # What this process says about itself on the settings check, so Upstate can confirm a deploy
    # even while the process is idle: its process type, the version it runs and when it started,
    # as three request headers. All three or none.
    #
    # Sent only by a process that has run for a minute and is not a console, a `rails runner`
    # script or a Rake task. Every process that checks says it (each Puma worker too): Upstate
    # writes only when a value is new, so there is nothing to coordinate across forks.
    module Running
      AFTER = 60
      EARLY = (75..105) # seconds after boot for the one extra check, random
      PROCESS = /\A[A-Za-z0-9_.\-]{1,40}\z/
      VERSION_FORMAT = %r{\A[A-Za-z0-9_.\-+:/@]{1,128}\z}

      @served = false
      # This process's own start: the gem's load, or the fork that made it (a preloaded Puma
      # worker would otherwise report its master's start).
      @booted_at = BOOTED_AT
      @booted_monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      class << self
        attr_writer :served
        attr_reader :booted_at

        def forked!
          @booted_at = Time.now.utc
          @booted_monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @served = false
        end

        # Called for every request: a process that has served one is part of the web app.
        def served!
          @served = true
        end

        # The process type to name to Upstate, which then counts it as part of the app: the one
        # rule for both the `?process=` query and the headers. The configured role, else a
        # detected job process, else "web" once it has served a request; nil for a process
        # under a minute old, a console, a runner or a Rake task.
        def process
          return nil if uptime < AFTER || one_off?

          config = Upstate::Rails.config
          role = config.role
          name = (config.role_configured? || role != "web") ? role : ("web" if @served)
          name if name&.match?(PROCESS)
        rescue StandardError
          nil
        end

        def headers
          process = self.process
          version = Reporter.app_version
          return {} unless process && version != "unknown" && version.match?(VERSION_FORMAT)

          {"Upstate-Process" => process, "Upstate-Version" => version, "Upstate-Booted-At" => booted_at.iso8601}
        rescue StandardError
          {}
        end

        # Seconds until the extra check of a process too young to name itself on its first one,
        # or nil when none is needed.
        def early_check_in
          age = uptime
          return nil if age >= AFTER || one_off?

          rand(EARLY) - age
        rescue StandardError
          nil
        end

        def uptime = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @booted_monotonic

        # A console, a `rails runner` script, a Rake or release task: not a running part of the app.
        def one_off?
          return true if defined?(::Rails::Console) || defined?(::Rails::Command::RunnerCommand)
          return true if rake_tasks?

          !defined?(::Rails::Server) && %w[rails rake irb].include?(File.basename($PROGRAM_NAME.to_s))
        end

        private

        def rake_tasks?
          !!(defined?(::Rake) && ::Rake.respond_to?(:application) && !::Rake.application.top_level_tasks.empty?)
        end
      end
    end
  end
end

# Runs in the child, at the fork itself.
ActiveSupport::ForkTracker.after_fork { Upstate::Rails::Running.forked! }
