# frozen_string_literal: true

module Upstate
  module Rails
    # Builds the schema 1 response. Every section rescues its own errors and reports nil.
    class Health
      SCHEMA = 1

      # `read_only` builds the response without any write or side effect: the cache probe,
      # the job-system read (Sidekiq's process set prunes dead entries when loaded) and
      # recurring-job tables (Solid Queue) and action rollups are skipped. Used by the local verify.
      def self.call(now: Time.now, read_only: false)
        new(now, read_only: read_only).call
      end

      def initialize(now, read_only: false)
        @now = now
        @read_only = read_only
      end

      # => [http_status, body_hash]
      def call
        database = section { Sections.database }
        jobs, solid_queue = (@read_only ? nil : section { Jobs.call(now: @now) }) || [nil, nil]

        body = {
          schema: SCHEMA,
          version: version,
          reporter: {name: "upstate-rails", version: Upstate::Rails::VERSION},
          rails: section { {version: ::Rails.version, environment: ::Rails.env.to_s} },
          ruby: section { {version: RUBY_VERSION, yjit: yjit?} },
          booted_at: BOOTED_AT.iso8601,
          database: database,
          active_record_pool: section { Sections.active_record_pool },
          puma: section { Sections.puma },
          process: section { Sections.process },
          jobs: jobs,
          cache: @read_only ? nil : section { Sections.cache },
          actions: @read_only ? nil : section { actions },
          job_runs: @read_only ? nil : section { job_runs }
        }
        body[:solid_queue] = solid_queue if solid_queue
        recurring = @read_only ? nil : section { Recurring.call(now: @now) }
        body[:recurring] = recurring if recurring
        queues = @read_only ? nil : section { queue_progress }
        body[:queue_progress] = queues if queues && !queues.empty?

        status = database && database[:ok] == false ? 503 : 200
        [status, body]
      end

      private

      def version
        %w[UPSTATE_REVISION APP_VERSION KAMAL_VERSION REVISION].map { |k| ENV[k] }.find { |v| !v.to_s.strip.empty? }&.strip || "unknown"
      end

      def yjit?
        !!(defined?(::RubyVM::YJIT) && ::RubyVM::YJIT.enabled?)
      end

      def actions
        Upstate::Rails.rollup.flush!
        budget(ActionStore.merged(now: @now).map { |m| {minute: m[:minute].iso8601, items: m[:items], dropped: m[:dropped]} })
      end

      # Runs of ActiveJob jobs this container executed, per class and minute. No database time.
      def job_runs
        Upstate::Rails.job_rollup.flush!
        budget(ActionStore.merged(now: @now, kind: :jobs).map do |m|
          {minute: m[:minute].iso8601, items: m[:items].map { |i| i.except(:db_ms) }, dropped: m[:dropped]}
        end)
      end

      # The observer sends every container's body in one observation of at most 256 KiB and drops
      # whole reports when it is over, so each rollup section keeps the newest minutes that fit in
      # this many bytes of JSON. Older minutes were already sent by earlier polls.
      SECTION_BUDGET_BYTES = 32_768

      def budget(minutes, limit = SECTION_BUDGET_BYTES)
        kept = []
        bytes = 0
        minutes.reverse_each do |minute|
          size = JSON.generate(minute).bytesize
          break if !kept.empty? && bytes + size > limit

          kept.unshift(minute)
          bytes += size
        end
        kept
      end

      def queue_progress
        callback = Upstate::Rails.queue_progress
        return unless callback

        samples = callback.call(@now)
        return unless samples.is_a?(Array)

        samples.first(10).filter_map do |sample|
          next unless sample.is_a?(Hash)
          next unless sample.key?(:oldest_eligible_at) && sample.key?(:last_terminal_failure_at)

          sample.slice(:key, :max_wait_seconds, :notifications).merge(
            oldest_eligible_at: queue_timestamp(sample[:oldest_eligible_at]),
            last_terminal_failure_at: queue_timestamp(sample[:last_terminal_failure_at])
          )
        rescue StandardError
          nil
        end
      end

      def queue_timestamp(value)
        value&.getutc&.iso8601(6)
      end

      def section
        yield
      rescue StandardError, NotImplementedError
        nil
      end
    end
  end
end
