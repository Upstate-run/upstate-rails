# frozen_string_literal: true

module Upstate
  module Rails
    # What becomes of a job run that failed: `recovered` or `gave_up`, sent once under the run's
    # id (Active Job's `job_id`). A run is only called recovered when it carries the mark set as
    # `retry_job` re-enqueued it after an error, so an attempt number alone never counts. When
    # Active Job cannot say, nothing is sent. Nor for a `perform` that enqueues its own job again:
    # that run has not ended.
    module JobRetries
      MARK = "upstate_failed"
      RUN_ID = /\A[A-Za-z0-9._:\-]{1,128}\z/
      # Queue adapters that do not run a job again by themselves after it raises.
      NO_REDELIVERY = %w[solid_queue resque async inline test].freeze

      # Prepended into ActiveJob::Base. A job that never failed gains no work here beyond
      # these checks.
      module JobMeta
        def serialize
          data = super
          data[MARK] = true if @upstate_failed
          data
        end

        def deserialize(job_data)
          super
          @upstate_failed = true if job_data[MARK]
        end

        def perform_now
          @upstate_requeued = nil
          super
        end

        # An `around_perform` can skip `perform`, or swallow its error, without a sign of it.
        def run_callbacks(kind, *args, &block)
          return super unless kind == :perform && block && @upstate_failed

          super(kind, *args) do
            block.call.tap { @upstate_ran = true }
          end
        end

        def enqueue(options = {})
          result = super
          @upstate_requeued = true if result
          result
        end

        def retry_job(options = {})
          JobRetries.retrying(self, options[:error])
          super
        end

        def rescue_with_handler(exception)
          handled = super
          @upstate_rescued = true if handled
          handled
        end
      end

      class << self
        # Called before the job is enqueued again, so the mark travels with it.
        def retrying(job, error)
          job.instance_variable_set(:@upstate_requeued, true)
          return unless error && Errors.capturable? && !Errors.ignored?(error)

          job.instance_variable_set(:@upstate_failed, true)
        rescue StandardError
          nil
        end

        # Active Job stopped retrying, or discarded the job.
        def giving_up(job, error)
          job.instance_variable_set(:@upstate_gave_up, true) unless Errors.ignored?(error)
        rescue StandardError
          nil
        end

        # One `perform` ended. `payload` is that of `perform.active_job`.
        def performed(job, payload)
          gave_up = take(job, :@upstate_gave_up)
          requeued = take(job, :@upstate_requeued)
          rescued = take(job, :@upstate_rescued)
          ran = take(job, :@upstate_ran)
          return unless gave_up || job.instance_variable_get(:@upstate_failed)

          # Read before the decision, so that an `off` in between refuses the outcome.
          generation = Reporter.instance.generation
          return unless Errors.capturable?

          raised = payload[:exception_object]
          if gave_up
            # An error raised on to a queue that retries by itself is not the end of the job.
            report(job, "gave_up", generation) unless requeued || (raised && redelivers?(job))
          elsif ran && !(raised || requeued || rescued || payload[:aborted])
            # Recovered is said once. A run that gave up keeps the mark: started again by hand, it
            # may still recover.
            job.instance_variable_set(:@upstate_failed, nil) if report(job, "recovered", generation)
          end
        rescue StandardError
          nil
        end

        # The run fields of a job error's context. `counted` says the error came through Active
        # Job's own retry or discard, whose `executions` is the attempt number. Elsewhere it is
        # only trusted where the queue never re-runs a job itself. The maximum is not known:
        # each `retry_on` keeps its own.
        def context(job, counted:, wait: nil)
          id = run_id(job)
          return {} unless id

          ctx = {"run_id" => id}
          attempt = attempt(job)
          ctx["attempt"] = attempt if attempt && (counted || !redelivers?(job))
          seconds = wait.respond_to?(:to_i) ? wait.to_i : 0
          ctx["retry_in"] = seconds if seconds > 0
          ctx
        rescue StandardError
          {}
        end

        def redelivers?(job)
          adapter = job.class.queue_adapter_name.to_s
          return false if NO_REDELIVERY.include?(adapter)
          return true unless adapter == "good_job" && defined?(::GoodJob) && ::GoodJob.respond_to?(:retry_on_unhandled_error)

          ::GoodJob.retry_on_unhandled_error != false
        rescue StandardError
          true
        end

        private

        def take(job, name)
          value = job.instance_variable_get(name)
          job.instance_variable_set(name, nil) if value
          value
        end

        def run_id(job)
          id = job.job_id if job.respond_to?(:job_id)
          id if id.is_a?(String) && RUN_ID.match?(id)
        end

        def attempt(job)
          n = job.executions if job.respond_to?(:executions)
          n if n.is_a?(Integer) && n > 0
        end

        def report(job, outcome, generation)
          id = run_id(job)
          attempt = attempt(job)
          return unless id && attempt

          item = {"run_id" => id, "outcome" => outcome, "attempt" => attempt, "at" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")}
          Reporter.instance.job_outcome(item, generation: generation)
        end
      end
    end
  end
end
