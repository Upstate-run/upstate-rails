# frozen_string_literal: true

require "test_helper"
require "json"
require "zlib"
require "stringio"

# Interleavings between the first answer, an `off`, the exit flush and capturing threads. Each
# one is forced through a hook or a stub; nothing here depends on timing.
class StartupRaceTest < Minitest::Test
  Settings = Upstate::Rails::Settings
  Reporter = Upstate::Rails::Reporter
  Errors = Upstate::Rails::Errors

  def setup
    @config = Upstate::Rails.config
    @saved = @config.instance_variable_get(:@errors)
    @config.errors = nil
    @saved_env = ENV.to_h.slice("UPSTATE_HEALTH_TOKEN", "UPSTATE_ERRORS")
    ENV["UPSTATE_HEALTH_TOKEN"] = "tok_test_value"
    ENV.delete("UPSTATE_ERRORS")
    Errors.reset_for_tests!
    @sent = []
    @mode = "counts"
    use_settings
    use_reporter
  end

  def teardown
    Settings.instance.stop
    Reporter.reset!
    ENV["UPSTATE_HEALTH_TOKEN"] = @saved_env["UPSTATE_HEALTH_TOKEN"]
    ENV["UPSTATE_ERRORS"] = @saved_env["UPSTATE_ERRORS"]
    @config.errors = @saved
  end

  def use_settings
    fetcher = -> { [200, {"errors" => @mode, "check_after" => 300}] }
    Settings.instance_variable_set(:@instance, Settings.new(thread: false, fetcher: fetcher))
  end

  def use_reporter(thread: false, &before_answering)
    sender = lambda do |gz|
      before_answering&.call
      @sent << JSON.parse(Zlib::GzipReader.new(StringIO.new(gz)).read)
      [202, {}, nil]
    end
    Reporter.instance_variable_set(:@instance, Reporter.new(sender: sender, thread: thread))
  end

  def reporter = Reporter.instance
  def settings = Settings.instance
  def messages = @sent.flat_map { |body| body.fetch("errors", []) }.map { |e| e["message"] }
  def capture(message) = Errors.capture(RuntimeError.new(message), kind: "request")

  def item(message)
    {"kind" => "job", "class" => "E", "message" => message, "at" => "2026-12-22T10:00:00Z", "frames" => []}
  end

  # `off` lands right after `capture` has rechecked that reporting is on.
  def test_an_off_right_after_the_recheck_refuses_the_item
    current = settings
    reporter.define_singleton_method(:hold) do |_item|
      current.check!
      :answered
    end
    original = Errors.method(:enabled?)
    calls = 0
    Errors.define_singleton_method(:enabled?) do
      on = original.call
      current.turn_off! if (calls += 1) == 2
      on
    end

    refute capture("late")
    assert_equal 2, calls
    assert_equal 0, reporter.queue_size
  ensure
    Errors.define_singleton_method(:enabled?, original) if original
  end

  # The exit flush runs at the moment the answer is being applied.
  def test_the_exit_flush_never_finds_the_held_errors_nowhere
    capture("boot")
    exited = nil
    target = reporter
    seen = @sent
    target.define_singleton_method(:release_held) do |on, &publish|
      unless exited
        exited = true
        target.flush_at_exit
        exited = seen.size
      end
      super(on, &publish)
    end
    settings.check!
    assert_equal 1, exited, "sent by the exit flush"
    assert_equal ["boot"], messages
  end

  # The answer has woken the reporter thread, which is still sending when the process exits.
  # The regular check says on while the exit's own request is in flight, and that one is refused.
  def test_a_refusal_at_exit_wins_over_an_answer_that_arrived_meanwhile
    [401, 403, 404].each do |status|
      asked = 0
      fetcher = lambda do
        next [200, {"errors" => "counts", "check_after" => 300}] if (asked += 1) > 1

        settings.check!
        [status, nil]
      end
      Settings.instance_variable_set(:@instance, Settings.new(thread: false, fetcher: fetcher))
      use_reporter
      Errors.reset_for_tests!
      capture("held #{status}")
      assert_equal 1, reporter.held_size

      reporter.flush_at_exit
      assert_equal 2, asked
      assert_empty messages
      assert_equal :off, settings.mode
    end
  end

  def test_the_exit_flush_waits_for_released_errors_already_being_sent
    started = Queue.new
    gate = Queue.new
    use_reporter(thread: true) do
      started << true
      gate.pop
    end
    capture("boot")
    settings.check!
    started.pop
    leaving = Thread.new { reporter.flush_at_exit }
    Thread.pass until !leaving.alive? || leaving.status == "sleep"
    assert leaving.alive?, "the exit did not wait"
    gate << true
    leaving.join
    assert_equal ["boot"], messages
  end

  def test_released_errors_obey_the_minute_limit
    clock = Time.at(1_000_000_020)
    Reporter.instance_variable_set(:@instance, Reporter.new(sender: ->(_) { [202, {}, nil] }, clock: -> { clock }, thread: false))
    2.times { reporter.hold(item("held a")) }
    reporter.hold(item("held b"))
    (Reporter::MAX_PER_MINUTE - 1).times { |n| reporter.enqueue(item("queued #{n}")) }
    settings.check!
    assert_equal Reporter::MAX_PER_MINUTE, reporter.queue_size, "one place was left"
    assert_equal 1, reporter.dropped
  end

  def test_a_released_error_joins_the_same_one_already_queued
    reporter.hold(item("same"))
    reporter.enqueue(item("same"))
    settings.check!
    assert_equal 1, reporter.queue_size
    reporter.flush
    assert_equal 2, @sent.first["errors"].first["count"]
  end

  def test_released_errors_evict_the_oldest_and_count_it
    clock = Time.at(1_000_000_020)
    Reporter.instance_variable_set(:@instance, Reporter.new(sender: ->(_) { [202, {}, nil] }, clock: -> { clock }, thread: false))
    reporter.hold(item("held"))
    Reporter::MAX_QUEUE.times do |n|
      clock += 60 if (n % Reporter::MAX_PER_MINUTE).zero?
      reporter.enqueue(item("queued #{n}"))
    end
    settings.check!
    assert_equal Reporter::MAX_QUEUE, reporter.queue_size
    assert_equal 1, reporter.dropped
  end

  # A first check slower than the wait, and any later one: freed before sleeping.
  def test_what_was_held_too_long_is_freed_before_waiting
    [300, 1].each do |seconds|
      Errors.reset_for_tests!
      use_settings
      use_reporter
      capture("early")
      settings.instance_variable_set(:@hold_until, 0)
      held_while_waiting = []
      current = reporter
      settings.define_singleton_method(:wait) { |_| held_while_waiting << current.held_size }
      settings.send(:pause, seconds)
      assert_equal [0], held_while_waiting
    end
  end

  def test_capturing_threads_while_the_answer_flips
    captured = 0
    lock = Mutex.new
    40.times do |round|
      Errors.reset_for_tests!
      @sent = []
      captured = 0
      use_settings
      use_reporter
      stop = false
      threads = 4.times.map do |t|
        Thread.new do
          n = 0
          until stop || n >= 100
            capture("round #{round} thread #{t} error #{n += 1}")
            lock.synchronize { captured += 1 }
            Thread.pass
          end
        end
      end
      8.times do
        @mode = "counts"
        settings.check!
        Thread.pass
        reporter.flush
        @mode = "off"
        settings.check!
        assert_equal 0, reporter.queue_size, "queued after off (round #{round})"
        assert_equal 0, reporter.held_size
        Thread.pass
      end
      stop = true
      threads.each(&:join)

      assert_equal 0, reporter.queue_size
      assert_equal messages.uniq.size, messages.size, "sent twice"
      sent = @sent.sum { |body| body.fetch("errors", []).sum { |e| e.fetch("count", 1) } }
      dropped = @sent.sum { |body| body.dig("dropped", "errors").to_i }
      assert_operator sent + dropped, :<=, captured, "counted as both sent and dropped"
    end
  end
end
