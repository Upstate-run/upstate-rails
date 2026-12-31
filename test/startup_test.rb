# frozen_string_literal: true

require "test_helper"
require "json"
require "socket"
require "zlib"
require "stringio"
require "rbconfig"

# Errors from before Upstate has said whether error reporting is on.
class StartupTest < Minitest::Test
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
    @answer = answer("details")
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

  def answer(mode) = [200, {"errors" => mode, "check_after" => 300}]

  def use_settings(**options)
    Settings.instance_variable_set(:@instance, Settings.new(thread: false, fetcher: -> { @answer }, **options))
  end

  def use_reporter(thread: false)
    sender = ->(gz) { @sent << JSON.parse(Zlib::GzipReader.new(StringIO.new(gz)).read); [202, {}, nil] }
    Reporter.instance_variable_set(:@instance, Reporter.new(sender: sender, thread: thread))
  end

  def reporter = Reporter.instance
  def check! = Settings.instance.check!
  def messages = @sent.flat_map { |body| body.fetch("errors", []) }.map { |e| e["message"] }

  def capture(message, **options)
    raise message
  rescue RuntimeError => e
    Errors.capture(e, kind: "request", **options)
  end

  def test_held_scrubbed_and_sent_once_upstate_says_on
    capture("boot password=hunter2")
    capture("boot again")
    assert_equal 2, reporter.held_size
    assert_equal 0, reporter.queue_size
    reporter.flush
    assert_empty @sent, "nothing leaves before the answer"

    check!
    assert_equal 0, reporter.held_size
    reporter.flush
    assert_equal ["boot password=[FILTERED]", "boot again"], messages
  end

  def test_requests_jobs_and_handled_errors_are_held
    app = Errors::Middleware.new(->(_) { raise "request boom" })
    assert_raises(RuntimeError) { app.call(Rack::MockRequest.env_for("/boot")) }
    Errors.install!
    ::Rails.error.report(RuntimeError.new("handled"), handled: true, severity: :error)
    ActiveSupport::Notifications.instrument("discard.active_job", error: RuntimeError.new("job boom"), job: Object.new)
    assert_equal 3, reporter.held_size

    check!
    reporter.flush
    assert_equal ["handled", "job boom", "request boom"], messages.sort
  end

  def test_the_answer_sends_without_waiting_for_the_interval
    use_reporter(thread: true)
    capture("boot")
    check!
    wait_until { messages == ["boot"] }
  end

  def test_thrown_away_when_the_answer_is_off_or_refused
    [answer("off"), [401, nil], [403, nil], [404, nil]].each do |refusal|
      Errors.reset_for_tests!
      use_settings
      use_reporter
      capture("early")
      assert_equal 1, reporter.held_size
      @answer = refusal
      check!
      assert_equal 0, reporter.held_size, refusal.inspect
      capture("while off")
      assert_equal 0, reporter.held_size

      @answer = answer("details")
      check!
      reporter.flush
      assert_empty @sent, refusal.inspect
    end
  end

  def test_a_failed_check_keeps_them_for_a_later_answer
    capture("early")
    @answer = [503, nil]
    check!
    assert_equal 1, reporter.held_size
    @answer = answer("counts")
    check!
    reporter.flush
    assert_equal ["early"], messages
  end

  def test_job_outcomes_wait_for_the_answer_with_the_held_errors
    capture("early")
    reporter.job_outcome(outcome("run-1"))
    # The reporter thread's tick while nothing may be sent yet.
    reporter.discard!
    reporter.flush
    assert_empty @sent

    @answer = answer("counts")
    check!
    reporter.flush
    assert_equal ["early"], messages
    assert_equal ["run-1"], run_ids
  end

  def test_a_job_outcome_alone_is_sent_on_the_answer
    reporter.job_outcome(outcome("run-1"))
    check!
    reporter.flush
    assert_equal ["run-1"], run_ids
  end

  def test_held_job_outcomes_go_on_an_off_answer_or_after_the_wait
    reporter.job_outcome(outcome("run-off"))
    @answer = answer("off")
    check!
    @answer = answer("counts")
    check!
    reporter.flush
    assert_empty run_ids

    use_reporter
    use_settings(hold_for: 0.05)
    reporter.job_outcome(outcome("run-late"))
    sleep 0.1
    check!
    reporter.flush
    assert_empty run_ids
  end

  def outcome(run_id) = {"run_id" => run_id, "outcome" => "recovered", "attempt" => 2, "at" => "2026-12-30T00:00:00Z"}
  def run_ids = @sent.flat_map { |body| body.fetch("job_outcomes", []) }.map { |o| o["run_id"] }

  def test_dropped_when_the_answer_is_not_known_in_time
    use_settings(hold_for: 0.05)
    capture("early")
    assert_equal 1, reporter.held_size
    sleep 0.1
    refute Errors.holding?
    capture("late")
    check!
    assert_equal 0, reporter.held_size
    reporter.flush
    assert_empty @sent
  end

  def test_the_settings_thread_frees_them_after_the_wait
    Settings.instance_variable_set(:@instance, Settings.new(fetcher: -> { [503, nil] }, first_check: 0.01, hold_for: 0.2))
    Settings.instance.ensure_polling
    capture("early")
    assert_equal 1, reporter.held_size
    wait_until { reporter.held_size.zero? }
  end

  def test_twenty_errors_repeats_counted_and_the_rest_reported_as_dropped
    25.times { |n| reporter.hold(item("error #{n}")) }
    reporter.hold(item("error 0"))
    assert_equal 20, reporter.held_size
    check!
    reporter.flush
    assert_equal 20, messages.size
    assert_equal "error 0", messages.first
    assert_equal 2, @sent.first["errors"].first["count"]
    assert_equal({"errors" => 5}, @sent.first["dropped"])
  end

  def test_a_full_buffer_adds_to_the_count_already_kept_without_a_run
    run = ->(message, id) { item(message).merge("context" => {"run_id" => id}) }
    reporter.hold(run.call("same", "r1"))
    reporter.hold(run.call("same", "r2"))
    18.times { |n| reporter.hold(item("error #{n}")) }
    3.times { |n| reporter.hold(run.call("same", "r#{n + 3}")) }
    check!
    reporter.flush

    counts = @sent.first["errors"].select { |e| e["message"] == "same" }.map { |e| e["count"] || 1 }
    assert_equal 5, counts.sum
  end

  def test_at_most_64_kilobytes
    20.times { |n| reporter.hold(item("#{n} #{"m" * 8_000}")) }
    assert_includes 1..19, reporter.held_size
    assert_operator reporter.instance_variable_get(:@held_bytes), :<=, 64 * 1024
  end

  def test_an_answer_that_arrives_while_the_item_is_built_still_sends_it
    check!
    Settings.instance.instance_variable_set(:@mode, :off)
    assert_equal :answered, reporter.hold(item("late"))
  end

  def test_a_forced_switch_holds_nothing
    @config.errors = false
    capture("off in the app")
    assert_equal 0, reporter.held_size
    @config.errors = true
    capture("forced on")
    assert_equal 0, reporter.held_size
    assert_equal 1, reporter.queue_size
  end

  def test_a_forked_child_does_not_send_what_the_parent_held
    capture("parent early")
    child = in_fork do
      held = reporter.held_size
      capture("child early")
      check!
      reporter.flush
      [held, messages]
    end
    assert_equal [0, ["child early"]], child

    check!
    reporter.flush
    assert_equal ["parent early"], messages
  end

  def test_a_child_exiting_does_not_send_what_the_parent_released
    capture("parent early")
    check!
    assert_equal 1, reporter.queue_size
    assert_equal [], in_fork { reporter.flush_at_exit; messages }
    reporter.flush
    assert_equal ["parent early"], messages
  end

  def test_a_child_of_an_unanswered_parent_gets_its_own_wait
    use_settings(hold_for: 0.3)
    capture("parent early")
    sleep 0.35
    assert_equal [true, 1], in_fork { [Errors.holding?, (capture("child") && false) || reporter.held_size] }
  end

  def test_exit_asks_once_and_sends
    asked = 0
    Settings.instance_variable_set(:@instance, Settings.new(thread: false, fetcher: -> { asked += 1; @answer }))
    capture("fatal at boot")
    reporter.flush_at_exit
    assert_equal 1, asked
    assert_equal ["fatal at boot"], messages
  end

  # The answer wakes the reporter thread; the exit waits for a send it has already begun.
  def test_exit_waits_for_a_send_the_answer_started
    sender = lambda do |_|
      sleep 0.3
      @sent << :done
      [202, {}, nil]
    end
    Reporter.instance_variable_set(:@instance, Reporter.new(sender: sender))
    settings = Settings.new(thread: false, fetcher: -> { @answer })
    # Lets the woken reporter thread take the queue before the exit looks at it.
    settings.define_singleton_method(:check_for_exit!) do
      super()
      sleep 0.1
    end
    Settings.instance_variable_set(:@instance, settings)
    capture("fatal at boot")
    reporter.flush_at_exit
    assert_equal [:done], @sent
  end

  def test_exit_asks_nothing_with_nothing_held
    Settings.instance_variable_set(:@instance, Settings.new(thread: false, fetcher: -> { flunk "asked" }))
    reporter.flush_at_exit
    assert_empty @sent
  end

  def test_exit_waits_no_longer_than_two_seconds_for_the_answer
    Settings.instance_variable_set(:@instance, Settings.new(thread: false, fetcher: -> { sleep 30 }))
    capture("early")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    reporter.flush_at_exit
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2.5
    assert_empty @sent
  end

  # A real process: boots, fails and exits before the first check is due.
  def test_a_process_that_raises_right_after_boot_is_reported
    assert_equal ["GET /ingest/v1/app-reports/settings", "POST /ingest/v1/app-reports"], run_boot_crash("details").map(&:first)
    assert_equal ["GET /ingest/v1/app-reports/settings"], run_boot_crash("off").map(&:first)
  end

  private

  def item(message)
    {"kind" => "job", "class" => "E", "message" => message, "at" => "2026-12-22T10:00:00Z", "frames" => []}
  end

  def wait_until
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
    until yield
      flunk "timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
  end

  # Runs the block in a real forked child and returns what it returned.
  def in_fork
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      writer.write(Marshal.dump(yield))
      writer.close
      exit!(0)
    end
    writer.close
    result = reader.read
    Process.wait(pid)
    Marshal.load(result)
  end

  def run_boot_crash(mode)
    server = TCPServer.new("127.0.0.1", 0)
    requests = []
    serving = Thread.new do
      loop do
        socket = server.accept
        line = socket.gets.to_s.split(" ").first(2).join(" ")
        length = 0
        while (header = socket.gets) && header != "\r\n"
          length = header.split(":", 2).last.to_i if header.downcase.start_with?("content-length:")
        end
        requests << [line, socket.read(length)]
        status, body = line.start_with?("GET") ? ["200 OK", JSON.generate(errors: mode)] : ["202 Accepted", ""]
        socket.write("HTTP/1.1 #{status}\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        socket.close
      end
    end
    script = <<~RUBY
      require "rails"
      require "action_controller/railtie"
      require "upstate/rails"
      class BootApp < ::Rails::Application
        config.root = #{TMP_ROOT.inspect}
        config.eager_load = false
        config.secret_key_base = "x" * 64
        config.logger = Logger.new(nil)
      end
      BootApp.initialize!
      ::Rails.error.record { raise "boot crash" }
    RUBY
    env = {"UPSTATE_HEALTH_TOKEN" => "tok_test_value", "UPSTATE_URL" => "http://127.0.0.1:#{server.addr[1]}", "UPSTATE_ERRORS" => nil, "RAILS_ENV" => "test"}
    pid = spawn(env, RbConfig.ruby, *$LOAD_PATH.flat_map { |p| ["-I", p] }, "-e", script, err: File::NULL, out: File::NULL)
    _, status = Process.wait2(pid)
    refute status.success?, "the error still ends the process"
    requests
  ensure
    serving&.kill
    server&.close
  end
end
