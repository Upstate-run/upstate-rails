# frozen_string_literal: true

require "test_helper"
require "socket"

class RunningTest < Minitest::Test
  Running = Upstate::Rails::Running
  Settings = Upstate::Rails::Settings

  def setup
    @config = Upstate::Rails.config
    @saved = %i[@role @errors].to_h { |name| [name, @config.instance_variable_get(name)] }
    @config.role = nil
    @config.instance_variable_set(:@detected_role, nil)
    Running.served = false
  end

  def teardown
    @saved.each { |name, value| @config.instance_variable_set(name, value) }
    @config.instance_variable_set(:@detected_role, nil)
    Running.served = false
  end

  # A process that has run for `age` seconds and is a server, not a one-off.
  def running(age: 120, one_off: false, env: {}, &block)
    with_env({"UPSTATE_REVISION" => "abc123", "UPSTATE_ROLE" => nil}.merge(env)) do
      Running.stub(:uptime, age) { Running.stub(:one_off?, one_off, &block) }
    end
  end

  def test_a_served_process_names_itself_web
    running do
      assert_empty Running.headers
      Running.served!
      assert_equal({"Upstate-Process" => "web", "Upstate-Version" => "abc123",
        "Upstate-Booted-At" => Upstate::Rails::BOOTED_AT.iso8601}, Running.headers)
    end
  end

  def test_a_configured_role_needs_no_request
    running(env: {"UPSTATE_ROLE" => "clock"}) { assert_equal "clock", Running.headers["Upstate-Process"] }
  end

  def test_a_detected_job_process_is_named_job
    @config.stub(:detect_role, "job") do
      running { assert_equal "job", Running.headers["Upstate-Process"] }
    end
  end

  def test_nothing_from_a_young_or_one_off_process
    Running.served!
    running(age: 59) { assert_empty Running.headers }
    running(one_off: true, env: {"UPSTATE_ROLE" => "worker"}) { assert_empty Running.headers }
  end

  def test_a_value_upstate_would_not_take_sends_none
    Running.served!
    running(env: {"UPSTATE_REVISION" => "has space"}) { assert_empty Running.headers }
    running(env: {"UPSTATE_REVISION" => nil, "APP_VERSION" => nil, "KAMAL_VERSION" => nil, "REVISION" => nil}) { assert_empty Running.headers }
    running(env: {"UPSTATE_ROLE" => "!!!"}) { assert_empty Running.headers }
  end

  def test_one_off_processes
    # The suite runs under Rake, which is itself one.
    Running.stub(:rake_tasks?, true) { assert Running.one_off? }
    Running.stub(:rake_tasks?, false) do
      program = $PROGRAM_NAME
      begin
        $PROGRAM_NAME = "bin/rails"
        assert Running.one_off?
        $PROGRAM_NAME = "puma"
        refute Running.one_off?
      ensure
        $PROGRAM_NAME = program
      end
    end
  end

  def test_a_request_through_the_middleware_marks_the_process_served
    Upstate::Rails::Errors::Middleware.new(->(_) { [200, {}, []] }).call(Rack::MockRequest.env_for("/"))
    running { assert_equal "web", Running.headers["Upstate-Process"] }
  end

  def test_the_early_check_falls_75_to_105_seconds_after_boot
    running(age: 2) { 50.times { assert_includes 73..103, Running.early_check_in } }
    running(age: 60) { assert_nil Running.early_check_in }
    running(age: 2, one_off: true) { assert_nil Running.early_check_in }
  end

  def test_the_early_deadline_outlasts_shorter_waits
    settings = Settings.new(thread: false)
    running(age: 2) do
      early_at = settings.send(:early_deadline)
      assert_equal 56, settings.send(:within, 56, early_at)
      assert_includes 70..104, settings.send(:within, 300, early_at)
      assert_equal 0, settings.send(:within, 300, Process.clock_gettime(Process::CLOCK_MONOTONIC) - 1)
    end
    assert_equal 300, settings.send(:within, 300, nil)
  end

  # A first request that starts before the minute and ends after it still leaves its check.
  def test_a_slow_first_check_does_not_lose_the_early_one
    age = 2
    asked = Queue.new
    fetcher = lambda do
      asked << age
      age = 90
      [200, {"errors" => "off", "check_after" => 300}]
    end
    @config.errors = nil
    Running.stub(:uptime, -> { age }) do
      Running.stub(:early_check_in, 0.05) do
        settings = Settings.new(first_check: 0.01, fetcher: fetcher)
        settings.ensure_polling
        assert_equal 2, asked.pop(timeout: 2)
        assert_equal 90, asked.pop(timeout: 2)
        settings.stop
      end
    end
  end

  def test_a_forked_child_has_its_own_start
    skip "no fork" unless Process.respond_to?(:fork)

    Running.served!
    reader, writer = IO.pipe
    parent = Running.booted_at
    pid = fork do
      reader.close
      writer.puts [Running.booted_at > parent, Running.uptime < 5, Running.instance_variable_get(:@served)].join(",")
      writer.close
      exit!(0)
    end
    writer.close
    assert_equal "true,true,false", reader.read.strip
    Process.wait(pid)
  end

  # The request a check really makes, from a process with a role.
  def request_from(age:, one_off: false)
    server = TCPServer.new("127.0.0.1", 0)
    requests = []
    thread = Thread.new do
      client = server.accept
      requests << client.gets("\r\n\r\n")
      client.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
      client.close
    end
    running(age: age, one_off: one_off, env: {"UPSTATE_ROLE" => "migration", "UPSTATE_HEALTH_TOKEN" => "tok_test_value",
                                              "UPSTATE_URL" => "http://127.0.0.1:#{server.addr[1]}"}) { Settings.new(thread: false).check! }
    thread.join(3)
    requests.first.downcase
  ensure
    server&.close
  end

  def test_a_process_that_has_run_a_minute_is_named_in_the_query_and_the_headers
    head = request_from(age: 120)
    assert_includes head, "/settings?process=migration "
    assert_includes head, "upstate-process: migration"
    assert_includes head, "upstate-version: abc123"
    assert_includes head, "upstate-booted-at: "
  end

  def test_a_young_or_one_off_command_with_a_role_names_nothing
    [request_from(age: 10), request_from(age: 120, one_off: true)].each do |head|
      assert_includes head, "/settings http"
      refute_includes head, "migration"
    end
  end

  def test_a_runner_script_is_one_off_whatever_its_role
    Running.stub(:rake_tasks?, false) do
      with_constants("Rails::Command::RunnerCommand" => Class.new) { assert Running.one_off? }
    end
  end
end
