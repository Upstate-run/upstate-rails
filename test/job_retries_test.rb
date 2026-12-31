# frozen_string_literal: true

require "test_helper"

class JobRetriesTest < Minitest::Test
  class Declined < StandardError; end
  class Gone < StandardError; end
  class Other < StandardError; end

  class ChargeJob < ActiveJob::Base
    self.queue_adapter = :test
    class_attribute :script, default: []

    retry_on Declined, attempts: 3, wait: 40
    discard_on Gone
    rescue_from(Other) { nil }

    def perform(_card)
      step = script.shift
      case step
      when :requeue then retry_job
      when :again then enqueue
      when Class then raise step, "no"
      end
    end
  end

  class BlockJob < ChargeJob
    retry_on(Declined, attempts: 2, wait: 0) { |_job, _error| nil }
  end

  class AgainJob < ChargeJob
    retry_on(Declined, attempts: 2, wait: 0) { |job, _error| job.enqueue }
  end

  def setup
    Upstate::Rails::Reporter.reset!
    Upstate::Rails::Errors.reset_for_tests!
    @config = Upstate::Rails.config
    @sent = []
    @reporter = Upstate::Rails::Reporter.new(sender: ->(_) { [202, {}, nil] }, thread: false)
    Upstate::Rails::Reporter.instance_variable_set(:@instance, @reporter)
    @saved = @config.instance_variable_get(:@errors)
    @config.errors = true
    @env = {"UPSTATE_HEALTH_TOKEN" => "tok_test_value"}
    ChargeJob.queue_adapter.enqueued_jobs.clear
  end

  def teardown
    @config.errors = @saved
    Upstate::Rails::Reporter.reset!
  end

  # Runs a job and then whatever it re-enqueues, from the serialized form, one step each.
  def run_job(*steps, job: ChargeJob)
    with_env(@env) do
      Upstate::Rails::Errors.install!
      ChargeJob.script = steps.dup
      current = job.new("4242 secret")
      (1..steps.size).each do
        begin
          current.is_a?(Hash) ? ActiveJob::Base.execute(current) : current.perform_now
        rescue Declined, RuntimeError
          nil
        end
        current = job.queue_adapter.enqueued_jobs.shift
        break unless current

        current = current.reject { |k, _| k.is_a?(Symbol) }
      end
    end
  end

  def items = @reporter.instance_variable_get(:@queue)
  def outcomes = @reporter.instance_variable_get(:@outcomes).map { |_, o| [o["outcome"], o["attempt"]] }

  def test_a_run_that_failed_and_then_succeeds_is_recovered_once
    run_job(Declined, Declined, :ok)

    assert_equal [["recovered", 3]], outcomes
    first = items.first["context"]
    assert_equal [1, 40], first.values_at("attempt", "retry_in")
    assert_equal items.map { |i| i["context"]["run_id"] }.uniq, [@reporter.instance_variable_get(:@outcomes).first.last["run_id"]]
    refute first.key?("max_attempts")
    refute_includes JSON.generate(items), "secret"
  end

  def test_a_first_success_says_nothing
    run_job(:ok)

    assert_empty outcomes
    assert_empty items
  end

  def test_exhausted_retries_gave_up
    run_job(Declined, Declined, Declined)

    assert_equal [["gave_up", 3]], outcomes
    assert_nil items.last["context"]["retry_in"]
  end

  def test_retry_on_with_a_block_and_discard_on_gave_up
    run_job(Declined, Declined, job: BlockJob)
    assert_equal [["gave_up", 2]], outcomes

    @reporter.discard!
    Upstate::Rails::Errors.reset_for_tests!
    run_job(Gone)
    assert_equal [["gave_up", 1]], outcomes
  end

  def test_a_discard_after_a_retry_gave_up_and_is_not_called_recovered
    run_job(Declined, Gone)

    assert_equal [["gave_up", 2]], outcomes
  end

  def test_a_swallowed_error_or_a_requeue_is_not_called_recovered
    run_job(Declined, Other)
    assert_empty outcomes

    run_job(Declined, :requeue)
    assert_empty outcomes
  end

  def test_a_requeue_without_an_error_then_success_says_nothing
    run_job(:requeue, :ok)

    assert_empty outcomes
  end

  def test_the_mark_survives_a_requeue_without_an_error
    run_job(Declined, :requeue, :ok)

    assert_equal [["recovered", 3]], outcomes
  end

  def test_a_queue_that_retries_by_itself_leaves_exhaustion_unknown
    Upstate::Rails::JobRetries.stub(:redelivers?, true) do
      run_job(Declined, Declined, Declined)
      assert_empty outcomes

      run_job(RuntimeError)
    end

    assert_nil items.last["context"]["attempt"]
    assert items.last["context"]["run_id"]
  end

  def test_an_unhandled_error_without_retries_is_not_called_given_up
    run_job(RuntimeError)

    assert_empty outcomes
    assert_equal 1, items.last["context"]["attempt"]
  end

  def test_queue_adapters_that_retry_by_themselves
    redelivers = ->(name) { Upstate::Rails::JobRetries.redelivers?(Struct.new(:class).new(Struct.new(:queue_adapter_name).new(name))) }

    assert redelivers.call("sidekiq")
    assert redelivers.call("delayed_job")
    refute redelivers.call("solid_queue")
  end

  def job_item(run_id)
    {"kind" => "job", "class" => "E", "message" => "m", "at" => "2026-12-03T10:00:00Z", "context" => {"worker" => "W", "run_id" => run_id, "attempt" => 1}}
  end

  def test_runs_stay_apart_and_fold_without_the_run_over_the_limit
    reporter = Upstate::Rails::Reporter.new(thread: false)
    reporter.enqueue(job_item("a"))
    reporter.enqueue(job_item("b"))
    reporter.enqueue(job_item("b"))
    198.times { |n| reporter.enqueue(job_item("x#{n}")) }
    3.times { |n| reporter.enqueue(job_item("y#{n}")) }
    queue = reporter.instance_variable_get(:@queue)

    assert_equal 2, queue.find { |i| i["context"]["run_id"] == "b" }["count"]
    assert_equal 201, queue.size
    assert_equal [nil, 3], [queue.last["context"]["run_id"], queue.last["count"]]
    assert_equal 0, reporter.dropped
  end

  def test_outcomes_are_bounded_counted_and_follow_their_errors
    bodies = []
    reporter = Upstate::Rails::Reporter.new(sender: ->(raw) { bodies << raw; [202, {}, nil] }, thread: false)
    60.times { |n| reporter.enqueue(job_item("e#{n}")) }
    with_env(@env) do
      600.times { |n| reporter.job_outcome({"run_id" => "r#{n}", "outcome" => "recovered"}) }
      reporter.flush
    end

    parsed = bodies.map { |raw| decode(raw) }
    assert_equal [false, true], parsed.first(2).map { |b| b.key?("job_outcomes") }
    assert_equal 500, parsed.sum { |b| Array(b["job_outcomes"]).size }
    assert_operator parsed.map { |b| Array(b["job_outcomes"]).size }.max, :<=, 50
    assert_equal 100, parsed.sum { |b| b.dig("dropped", "job_outcomes").to_i }
  end

  def test_a_job_that_enqueues_itself_again_says_nothing
    run_job(Declined, :again)

    assert_empty outcomes
  end

  class SkipJob < ChargeJob
    class_attribute :skip, default: false
    around_perform { |job, block| block.call unless job.class.skip }
  end

  def test_a_retry_whose_callback_skipped_perform_has_not_recovered
    with_env(@env) do
      Upstate::Rails::Errors.install!
      job = SkipJob.new("4242 secret")
      SkipJob.script = [Declined, :ok]
      job.perform_now
      SkipJob.skip = true
      job.perform_now
      assert_empty outcomes

      SkipJob.skip = false
      job.perform_now
      assert_equal [["recovered", 3]], outcomes
    end
  ensure
    SkipJob.skip = false
  end

  class SwallowJob < ChargeJob
    class_attribute :swallow, default: false
    around_perform do |job, block|
      block.call
    rescue Declined
      raise unless job.class.swallow
    end
  end

  def test_a_retry_whose_callback_swallowed_the_error_has_not_recovered
    with_env(@env) do
      Upstate::Rails::Errors.install!
      job = SwallowJob.new("4242 secret")
      SwallowJob.script = [Declined, Declined]
      job.perform_now
      SwallowJob.swallow = true
      job.perform_now

      assert_empty outcomes
    end
  ensure
    SwallowJob.swallow = false
  end

  def test_recovered_is_said_once
    with_env(@env) do
      Upstate::Rails::Errors.install!
      job = ChargeJob.new("4242 secret")
      ChargeJob.script = [Declined]
      3.times { job.perform_now }

      assert_equal [["recovered", 2]], outcomes
      refute job.serialize.key?("upstate_failed")
    end
  end

  def test_a_handler_that_enqueues_the_job_again_has_not_given_up
    run_job(Declined, Declined, job: AgainJob)

    assert_empty outcomes
  end

  def test_an_outcome_decided_before_reporting_went_off_is_refused
    with_env(@env) do
      generation = @reporter.generation
      @reporter.discard!

      refute @reporter.job_outcome({"run_id" => "r1"}, generation: generation)
      @config.errors = false
      refute @reporter.job_outcome({"run_id" => "r2"}, generation: @reporter.generation)
    end
    assert_empty @reporter.instance_variable_get(:@outcomes)
  end

  def test_run_bases_stay_bounded_while_nothing_is_sent
    now = 0
    reporter = Upstate::Rails::Reporter.new(clock: -> { Time.at(now += 1) }, thread: false)
    1_500.times { |n| reporter.enqueue(job_item("r").merge("message" => "m#{n}")) }

    assert_operator reporter.instance_variable_get(:@run_bases).size, :<=, 500
  end

  def test_an_outcome_does_not_wait_for_errors_queued_after_it
    bodies = []
    reporter = Upstate::Rails::Reporter.new(sender: ->(raw) { bodies << raw; [202, {}, nil] }, thread: false)
    with_env(@env) do
      30.times { |n| reporter.enqueue(job_item("a#{n}")) }
      reporter.job_outcome({"run_id" => "r1", "outcome" => "recovered"})
      110.times { |n| reporter.enqueue(job_item("b#{n}")) }
      reporter.flush
    end

    assert_equal [true, false, false], bodies.map { |raw| decode(raw).key?("job_outcomes") }
  end

  private

  def decode(gz) = JSON.parse(Zlib.gunzip(gz))
end
