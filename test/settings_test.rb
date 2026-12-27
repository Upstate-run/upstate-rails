# frozen_string_literal: true

require "test_helper"

class SettingsTest < Minitest::Test
  Settings = Upstate::Rails::Settings

  def setup
    @answers = []
    @asked = 0
    @config = Upstate::Rails.config
    @saved = @config.instance_variable_get(:@errors)
    @config.errors = nil
    @env = {"UPSTATE_HEALTH_TOKEN" => "tok_test_value", "UPSTATE_ERRORS" => nil}
    @saved_token = ENV["UPSTATE_HEALTH_TOKEN"]
    @saved_errors_env = ENV["UPSTATE_ERRORS"]
    ENV["UPSTATE_HEALTH_TOKEN"] = "tok_test_value"
    ENV.delete("UPSTATE_ERRORS")
    @settings = build
    Upstate::Rails::Reporter.reset!
    Upstate::Rails::Reporter.instance_variable_set(:@instance, Upstate::Rails::Reporter.new(sender: ->(_) { [202, {}, nil] }, thread: false))
  end

  def teardown
    ENV["UPSTATE_HEALTH_TOKEN"] = @saved_token
    ENV["UPSTATE_ERRORS"] = @saved_errors_env
    @settings.stop
    Upstate::Rails::Reporter.reset!
    @config.errors = @saved
  end

  def build(**options)
    Settings.new(thread: false, fetcher: -> { @asked += 1; @answers.shift }, **options)
  end

  def answer(mode, check_after = 300) = [200, {"errors" => mode, "check_after" => check_after}]

  def use(settings)
    @settings = settings
    Settings.instance_variable_set(:@instance, settings)
  end

  def test_sampling_level_follows_the_answer_and_defaults_to_off
    use(@settings)
    assert_equal :off, @settings.sampling
    @answers = [[200, {"errors" => "counts", "performance" => "above_p95"}], [200, {"errors" => "counts", "performance" => "all"}],
      [200, {"errors" => "counts", "performance" => "bogus"}], [200, {"errors" => "counts"}], [200, {"errors" => "details", "performance" => "slowest"}],
      [200, {"errors" => "off", "performance" => "all"}]]
    @settings.check!
    assert_equal :above_p95, @settings.sampling
    @settings.check!
    assert_equal :all, @settings.sampling
    @settings.check!
    assert_equal :off, @settings.sampling, "an unknown level is off"
    @settings.check!
    assert_equal :off, @settings.sampling, "a server that predates the field is off"
    @settings.check!
    assert_equal :slowest, @settings.sampling
    @settings.check!
    assert_equal :off, @settings.sampling, "a push is refused while Error reporting is off"
  end

  def test_subscribers_exist_only_while_a_level_is_on
    use(@settings)
    @answers = [[200, {"errors" => "counts", "performance" => "all"}], [200, {"errors" => "counts", "performance" => "off"}]]
    @settings.check!
    assert Upstate::Rails.instance_variable_get(:@perf_subscribers)
    @settings.check!
    assert_nil Upstate::Rails.instance_variable_get(:@perf_subscribers)
  end

  def test_sampling_turns_off_on_404_and_when_a_push_is_refused_but_a_failed_check_keeps_it
    use(@settings)
    @answers = [[200, {"errors" => "counts", "performance" => "all"}], [503, nil], [404, nil]]
    @settings.check!
    @settings.check!
    assert_equal :all, @settings.sampling
    @settings.check!
    assert_equal :off, @settings.sampling
    @answers = [[200, {"errors" => "counts", "performance" => "all"}]]
    @settings.check!
    @settings.turn_off!
    assert_equal :off, @settings.sampling
  end

  def test_a_forced_on_app_takes_the_sampling_level_but_not_the_errors_answer
    use(@settings)
    @config.errors = true
    @answers = [[200, {"errors" => "counts", "performance" => "all"}]]
    @settings.check!
    assert_equal :all, @settings.sampling
    assert_equal :off, @settings.mode
    assert Upstate::Rails::Errors.enabled?
  end

  def test_starts_off_and_captures_nothing
    use(@settings)
    with_env(@env) do
      refute @settings.active?
      refute Upstate::Rails::Errors.enabled?
      refute Upstate::Rails::Errors.capture(raise_error, kind: "request")
      assert_equal 0, Upstate::Rails::Reporter.instance.queue_size
    end
  end

  def test_follows_the_answer_and_captures_only_while_on
    use(@settings)
    with_env(@env) do
      @answers = [answer("counts"), answer("details"), answer("off")]
      @settings.check!
      assert Upstate::Rails::Errors.enabled?
      assert Upstate::Rails::Errors.capture(raise_error, kind: "request")
      assert_equal 1, Upstate::Rails::Reporter.instance.queue_size

      @settings.check!
      assert_equal :details, @settings.mode
      assert Upstate::Rails::Errors.enabled?

      @settings.check!
      assert_equal :off, @settings.mode
      refute Upstate::Rails::Errors.enabled?
      assert_equal 0, Upstate::Rails::Reporter.instance.queue_size, "going off discards what was queued"
      refute Upstate::Rails::Errors.capture(raise_error, kind: "request")
    end
  end

  def test_next_check_follows_check_after_clamped_with_jitter
    @answers = [answer("counts", 600)]
    assert_includes 540..660, @settings.check!
    assert_equal 600, @settings.check_after

    @answers = [answer("counts", 5)]
    @settings.check!
    assert_equal 60, @settings.check_after

    @answers = [answer("counts", 999_999)]
    @settings.check!
    assert_equal 3600, @settings.check_after

    @answers = [answer("counts", "soon")]
    @settings.check!
    assert_equal 300, @settings.check_after

    200.times { assert_includes 270..330, Settings.jitter(300) }
    assert_includes 4..6, Settings.jitter(5)
  end

  def test_a_failed_check_keeps_the_last_answer_and_backs_off
    @answers = [answer("counts")]
    @settings.check!
    failures = [nil, [500, nil], [503, {}], [429, nil], [200, nil], [200, {"errors" => "banana"}], [200, {"nothing" => 1}]]
    delays = failures.map do |failure|
      @answers = [failure]
      @settings.check!
    end
    assert_equal :counts, @settings.mode
    assert_equal failures.size, @settings.failures
    assert_includes 54..66, delays.first
    assert_includes 108..132, delays[1]
    assert delays.all? { |d| d <= 330 }, "never beyond check_after"

    @answers = [answer("details")]
    @settings.check!
    assert_equal :details, @settings.mode
    assert_equal 0, @settings.failures
  end

  def test_a_fetcher_that_raises_is_a_failure_and_never_raises
    s = Settings.new(thread: false, fetcher: -> { raise "boom" })
    assert_includes 54..66, s.check!
    assert_equal :off, s.mode
    assert_equal 1, s.failures
  end

  def test_a_failed_first_check_stays_off
    @answers = [[nil]]
    @settings.check!
    assert_equal :off, @settings.mode
  end

  def test_401_403_and_404_leave_it_off_and_wait_fifteen_minutes
    [401, 403, 404].each do |status|
      @answers = [answer("counts")]
      @settings.check!
      assert_equal :counts, @settings.mode
      @answers = [[status, {"error" => {"code" => "x"}}]]
      delay = @settings.check!
      assert_equal :off, @settings.mode
      assert_includes 810..990, delay
      assert_equal 0, @settings.failures
    end
  end

  def test_turn_off_discards_until_the_next_check
    use(@settings)
    @answers = [answer("counts"), answer("counts")]
    @settings.check!
    @settings.turn_off!
    assert_equal :off, @settings.mode
    @settings.check!
    assert_equal :counts, @settings.mode
  end

  def test_a_403_push_turns_auto_off_and_forced_on_stays_on
    use(@settings)
    @answers = [answer("counts")]
    @settings.check!
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { [403, {}, {"error" => {"code" => "reporting_disabled"}}] }, thread: false)
    reporter.enqueue({"kind" => "request", "class" => "Boom", "message" => "m", "at" => "2026-12-03T10:15:00Z"})
    reporter.flush
    assert_equal :off, @settings.mode

    @settings.check! if @answers.push(answer("counts"))
    @config.errors = true
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { [403, {}, {"error" => {"code" => "reporting_disabled"}}] }, thread: false)
    reporter.enqueue({"kind" => "request", "class" => "Boom", "message" => "m", "at" => "2026-12-03T10:15:00Z"})
    reporter.flush
    assert_equal :counts, @settings.mode
  end

  def test_the_real_thread_asks_in_the_background_without_blocking_the_caller
    gate = Queue.new
    asked = Queue.new
    s = Settings.new(first_check: 0.01, fetcher: -> { asked << 1; gate.pop; [200, {"errors" => "counts", "check_after" => 300}] })
    use(s)
    with_env(@env) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      refute s.active?, "answers off at once while the first check is still running"
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.5
      assert_equal 1, asked.pop
      gate << :go
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
      sleep 0.01 until s.active? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      assert_equal :counts, s.mode
    end
  end

  def test_polling_asks_for_the_sampling_level_unless_the_app_is_forced_off
    [[true, true], [nil, true], [false, false]].each do |forced, asks|
      @asked = 0
      @config.errors = forced
      s = Settings.new(first_check: 0.01, fetcher: -> { @asked += 1; [200, {"errors" => "counts", "performance" => "all"}] })
      use(s)
      with_env(@env) do
        s.ensure_polling
        sleep 0.2
      end
      asks ? assert_operator(@asked, :>=, 1, "errors=#{forced.inspect}") : assert_equal(0, @asked)
      s.stop
    end
  end

  def test_forced_off_never_asks_and_forced_on_does_not_ask
    s = Settings.new(first_check: 0.01, fetcher: -> { @asked += 1; answer("counts") })
    use(s)
    with_env(@env) do
      @config.errors = false
      refute Upstate::Rails::Errors.enabled?
      @config.errors = true
      assert Upstate::Rails::Errors.enabled?
      sleep 0.15
      assert_equal 0, @asked
    end
  end

  def test_no_token_means_off_and_nothing_asked
    s = Settings.new(first_check: 0.01, fetcher: -> { @asked += 1; answer("counts") })
    use(s)
    with_env(@env.merge("UPSTATE_HEALTH_TOKEN" => nil)) do
      refute Upstate::Rails::Errors.enabled?
      sleep 0.15
      assert_equal 0, @asked
    end
  end

  def test_the_real_fetch_sends_only_the_bearer_to_the_settings_path
    requests = []
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    thread = Thread.new do
      client = server.accept
      requests << client.gets("\r\n\r\n")
      body = JSON.generate(errors: "counts", check_after: 120)
      client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      client.close
    end
    s = Settings.new(thread: false)
    @config.role = nil
    with_env("UPSTATE_HEALTH_TOKEN" => "tok_test_value", "UPSTATE_URL" => "http://127.0.0.1:#{port}", "UPSTATE_ROLE" => "clock") do
      s.check!
    end
    thread.join(3)
    assert_match %r{\AGET /ingest/v1/app-reports/settings\?process=clock HTTP/1.1}, requests.first
    assert_match "authorization: Bearer tok_test_value", requests.first.downcase.sub("bearer tok_test_value", "Bearer tok_test_value")
    assert_equal :counts, s.mode
    assert_equal 120, s.check_after
  ensure
    server&.close
  end

  def test_a_server_or_a_configured_role_names_the_process_and_a_console_or_task_does_not
    config = Upstate::Rails::Configuration.new
    program = $PROGRAM_NAME
    with_env("UPSTATE_ROLE" => nil) do
      {"puma" => "web", "bin/jobs" => "job", "bin/rails" => nil, "/usr/bin/rake" => nil}.each do |name, expected|
        $PROGRAM_NAME = name
        actual = Upstate::Rails::Configuration.new.process_name
        expected ? assert_equal(expected, actual, name) : assert_nil(actual, name)
      end
      $PROGRAM_NAME = "/app/script/maintenance.rb"
      with_constants("Rails::Command::RunnerCommand" => Class.new) do
        assert_nil config.process_name
        config.role = "clock"
        assert_equal "clock", config.process_name
      end
    end
  ensure
    $PROGRAM_NAME = program
  end

  def test_reporting_going_off_mid_flush_sends_no_further_part_and_restores_nothing
    use(@settings)
    @answers = [answer("counts")]
    @settings.check!
    sent = []
    reporter = Upstate::Rails::Reporter.new(sender: ->(gz) {
      sent << 1
      Upstate::Rails::Settings.instance.turn_off!
      [503, {}, nil]
    }, thread: false)
    Upstate::Rails::Reporter.instance_variable_set(:@instance, reporter)
    2.times { |i| reporter.enqueue({"kind" => "request", "class" => "Boom#{i}", "message" => "m", "at" => "2026-12-03T10:15:00Z"}) }
    reporter.flush
    assert_equal 1, sent.size
    assert_equal 0, reporter.queue_size, "a failed send must not restore discarded errors"
  end

  def test_turning_back_on_clears_the_403_pause_of_auto
    use(@settings)
    @answers = [answer("counts")]
    @settings.check!
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { [403, {}, {"error" => {"code" => "reporting_disabled"}}] }, thread: false)
    Upstate::Rails::Reporter.instance_variable_set(:@instance, reporter)
    reporter.enqueue({"kind" => "request", "class" => "Boom", "message" => "m", "at" => "2026-12-03T10:15:00Z"})
    reporter.flush
    assert reporter.paused?
    assert_equal :off, @settings.mode
    @answers = [answer("counts")]
    @settings.check!
    refute reporter.paused?, "a new on answer after off ends the pause"
  end

  def test_a_forked_web_worker_restarts_polling_from_the_request_path_and_keeps_the_answer
    started = Queue.new
    s = Settings.new(first_check: 0.01, fetcher: -> { started << 1; [200, {"errors" => "details", "check_after" => 300}] })
    use(s)
    with_env(@env) do
      # Pretend this object was created by a parent process that has since forked.
      s.instance_variable_set(:@pid, Process.pid - 1)
      s.instance_variable_set(:@mode, :counts)
      s.instance_variable_set(:@thread, Thread.new {}.tap(&:join))
      app = Upstate::Rails::Errors::Middleware.new(->(_) { [200, {}, []] })
      app.call({})
      assert_equal :counts, s.mode, "the inherited answer is kept"
      assert_equal 1, started.pop
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
      sleep 0.01 until s.mode == :details || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      assert_equal :details, s.mode
    end
  end

  def test_a_flush_that_sees_reporting_go_off_does_not_rebuild_job_runs
    use(@settings)
    @answers = [answer("counts")]
    @settings.check!
    sent = []
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) {
      sent << 1
      Upstate::Rails::Settings.instance.turn_off!
      [202, {}, nil]
    }, thread: false)
    Upstate::Rails::Reporter.instance_variable_set(:@instance, reporter)
    reporter.define_singleton_method(:job_runs_payload) { [{minute: "2026-12-03T10:15:00Z", minute_epoch: 1, items: [], dropped: 0}] }
    reporter.enqueue({"kind" => "request", "class" => "Boom", "message" => "m", "at" => "2026-12-03T10:15:00Z"})
    reporter.flush
    assert_equal 1, sent.size, "the second loop iteration must not send the job runs again"
  end

  def test_a_capture_begun_before_a_discard_is_refused
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { [202, {}, nil] }, thread: false)
    item = {"kind" => "request", "class" => "Boom", "message" => "m", "at" => "2026-12-03T10:15:00Z"}
    generation = reporter.generation
    reporter.discard!
    refute reporter.enqueue(item, generation: generation)
    assert_equal 0, reporter.queue_size
    assert reporter.enqueue(item, generation: reporter.generation)
  end

  def test_a_flush_that_starts_after_reporting_went_off_sends_nothing
    @config.errors = nil
    sent = []
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { sent << 1; [202, {}, nil] }, thread: false)
    reporter.define_singleton_method(:job_runs_payload) { [{minute: "2026-12-03T10:15:00Z", minute_epoch: 1, items: [], dropped: 0}] }
    use(@settings)
    with_env(@env) { reporter.flush }
    assert_empty sent
  end

  def test_a_forked_child_with_an_inherited_generation_can_capture
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { [202, {}, nil] }, thread: false)
    item = {"kind" => "request", "class" => "Boom", "message" => "m", "at" => "2026-12-03T10:15:00Z"}
    3.times { reporter.discard! }
    reporter.instance_variable_set(:@pid, Process.pid - 1) # as inherited from a parent
    generation = reporter.generation
    assert reporter.enqueue(item, generation: generation)
    assert_equal 1, reporter.queue_size
  end

  def test_the_poller_asks_nothing_while_verifying
    s = Settings.new(first_check: 0.01, fetcher: -> { @asked += 1; answer("counts") })
    use(s)
    with_env(@env) do
      Upstate::Rails.stub(:verifying?, true) do
        s.active?
        sleep 0.15
      end
    end
    assert_equal 0, @asked
  end

  private

  def raise_error
    raise ArgumentError, "boom"
  rescue ArgumentError => e
    e
  end
end
