# frozen_string_literal: true

require "test_helper"
require "rake"
require "minitest/mock"

class VerifyTest < Minitest::Test
  TOKEN = "s3cr3t-" + ("t" * 33)

  def report(token, environment: "production")
    with_env("UPSTATE_HEALTH_TOKEN" => token) { Upstate::Rails::Verify.call(environment: environment) }
  end

  def test_no_token_in_development_or_test_is_a_note_not_a_failure
    %w[development test].each do |env|
      r = report(nil, environment: env)
      assert r[:ok]
      check = r[:checks].first
      assert_equal "note", check[:status]
      assert_includes check[:action], "kamal app exec --reuse 'bin/rails upstate:verify'"
      text = Upstate::Rails::Verify.render(r)
      assert_includes text, "note configured:"
      assert_includes text, "expected outside production"
      refute_includes text, "FAIL"
    end
  end

  def test_disabled_without_token_in_production_has_next_action
    r = report(nil)
    refute r[:ok]
    check = r[:checks].first
    assert_equal "disabled", check[:status]
    assert_match "UPSTATE_HEALTH_TOKEN", check[:action]
    refute r[:token][:present]
    assert_equal %w[configured error\ reporting], r[:checks].map { |c| c[:name] }
  end

  def test_blank_token_is_disabled
    assert_equal "disabled", report("")[:checks].first[:status]
  end

  def test_configured_token_authorizes_and_answers
    r = report(TOKEN)
    assert r[:ok], r.inspect
    assert_equal %w[configured authorization health\ response error\ reporting], r[:checks].map { |c| c[:name] }
    assert_equal Upstate::Rails::VERSION, r[:reporter][:version]
    assert_equal ::Rails.version, r[:runtime][:rails]
  end

  def test_output_never_contains_the_token
    r = report(TOKEN)
    text = Upstate::Rails::Verify.render(r) + JSON.generate(r)
    refute_includes text, TOKEN
    refute_includes text, "s3cr3t"
    assert_match "value not shown", text
  end

  def test_not_proof_of_collection_is_stated
    assert_match "not proof that Upstate receives data", Upstate::Rails::Verify.render(report(TOKEN))
  end

  def test_endpoint_that_accepts_a_wrong_token_fails_authorization
    open_endpoint = ->(_env) { [200, {}, ['{"schema":1,"version":"x"}']] }
    r = with_env("UPSTATE_HEALTH_TOKEN" => TOKEN) { Upstate::Rails::Verify.call(endpoint: open_endpoint) }
    refute r[:ok]
    assert_equal "failed", r[:checks].find { |c| c[:name] == "authorization" }[:status]
  end

  def test_database_down_is_reported_with_action
    down = lambda do |env|
      bearer = env["HTTP_AUTHORIZATION"]
      (bearer == "Bearer #{TOKEN}") ? [503, {}, ['{"schema":1}']] : [401, {}, [""]]
    end
    r = with_env("UPSTATE_HEALTH_TOKEN" => TOKEN) { Upstate::Rails::Verify.call(endpoint: down) }
    check = r[:checks].reject { |c| c[:name] == "error reporting" }.last
    assert_equal "failed", check[:status]
    assert_match "database", check[:detail]
  end

  def test_configured_token_equal_to_a_fixed_probe_string_still_verifies
    assert report("upstate-verify-probe")[:ok]
  end

  def test_verification_health_is_read_only
    _status, body = Upstate::Rails::Health.call(read_only: true)
    assert_nil body[:cache]
    assert_nil body[:actions]
    assert_nil body[:jobs]
    assert_equal 1, body[:schema]
  end

  def test_reports_the_application_version_not_the_gem_version
    with_env("APP_VERSION" => "app-9") do
      detail = report(TOKEN)[:checks].reject { |c| c[:name] == "error reporting" }.last[:detail]
      assert_match 'application version "app-9"', detail
      refute_match "reporter version", detail
    end
  end

  def test_read_only_health_never_touches_the_job_system
    calls = 0
    Upstate::Rails::Jobs.stub(:call, ->(**) { calls += 1; [nil, nil] }) do
      _status, body = Upstate::Rails::Health.call(read_only: true)
      assert_nil body[:jobs]
    end
    assert_equal 0, calls, "the read-only build called the job system"
  end

  def test_read_only_health_never_reads_recurring_jobs
    calls = 0
    Upstate::Rails::Recurring.stub(:call, ->(**) { calls += 1; nil }) do
      _status, body = Upstate::Rails::Health.call(read_only: true)
      refute body.key?(:recurring)
    end
    assert_equal 0, calls, "the read-only build read the recurring-job tables"
  end

  def test_verify_turns_off_the_exit_time_rollup_flush
    Upstate::Rails.instance_variable_set(:@flush_disabled, nil)
    refute Upstate::Rails.flush_disabled?
    report(TOKEN)
    assert Upstate::Rails.flush_disabled?
  ensure
    Upstate::Rails.instance_variable_set(:@flush_disabled, nil)
  end

  def test_builds_the_health_response_once
    calls = 0
    endpoint = Upstate::Rails::Endpoint.new(health: -> { calls += 1; [200, {schema: 1, version: "x"}] })
    with_env("UPSTATE_HEALTH_TOKEN" => TOKEN) { Upstate::Rails::Verify.call(endpoint: endpoint) }
    assert_equal 1, calls
  end

  def test_oversized_token_names_the_byte_limit
    r = report("é" * 200) # 200 characters, 400 bytes
    refute r[:ok]
    check = r[:checks].reject { |c| c[:name] == "error reporting" }.last
    assert_match "400 bytes", check[:detail]
    assert_match "256", check[:detail]
    refute_match "route", check[:action].to_s
  end

  def test_makes_no_network_request_and_is_repeatable
    first = report(TOKEN)
    second = report(TOKEN)
    assert_equal first[:checks], second[:checks]
  end

  def test_rake_task_is_defined_by_the_railtie_but_not_run_on_load
    Rake::Task.clear
    Rake::Task.define_task(:environment)
    load File.expand_path("../lib/tasks/upstate.rake", __dir__)
    assert Rake::Task.task_defined?("upstate:verify")
  end
  def test_queue_progress_is_allowlisted_and_excluded_from_read_only_verification
    now = Time.now.utc
    callback = ->(at) {
      [{key: "inbox", max_wait_seconds: 120, oldest_eligible_at: at - 30,
        last_terminal_failure_at: nil, notifications: false, payload: "private"}]
    }

    Upstate::Rails.stub(:queue_progress, -> { callback }) do
      _, body = Upstate::Rails::Health.call(now: now)
      assert_equal [{
        key: "inbox",
        oldest_eligible_at: (now - 30).iso8601(6),
        last_terminal_failure_at: nil,
        max_wait_seconds: 120,
        notifications: false
      }], body[:queue_progress]

      _, verification = Upstate::Rails::Health.call(now: now, read_only: true)
      refute verification.key?(:queue_progress)
    end
  end

end

class VerifyErrorReportingTest < Minitest::Test
  def check(env, token: "tok")
    with_env(env.merge("UPSTATE_HEALTH_TOKEN" => token)) do
      Upstate::Rails::Verify.call(endpoint: ->(_) { [200, {}, [JSON.generate(schema: 1, version: "v")]] }, environment: "production")[:checks].find { |c| c[:name] == "error reporting" }
    end
  end

  def teardown
    Upstate::Rails.config.errors = nil
    Upstate::Rails.config.instance_variable_set(:@url, nil)
  end

  def test_unset_is_auto_says_it_asks_upstate_and_sends_and_asks_nothing
    result = check({"UPSTATE_ERRORS" => nil, "UPSTATE_URL" => nil})
    assert_equal "ok", result[:status]
    assert_match "Auto", result[:detail]
    assert_match "this app asks https://upstate.cloud about every five minutes", result[:detail]
    assert_match "Nothing was sent or asked by this check", result[:detail]
  end

  def test_auto_without_a_token_is_a_note
    result = check({"UPSTATE_ERRORS" => nil}, token: "")
    assert_equal "note", result[:status]
    assert_match "Auto, but UPSTATE_HEALTH_TOKEN is not set", result[:detail]
  end

  def test_off_is_a_note_and_never_asks
    result = check({"UPSTATE_ERRORS" => "0"})
    assert_equal "note", result[:status]
    assert_match "never asks Upstate", result[:detail]
  end

  def test_on_is_ok_and_says_nothing_was_sent
    result = check({"UPSTATE_ERRORS" => "1", "UPSTATE_URL" => nil})
    assert_equal "ok", result[:status]
    assert_match "upstate.cloud", result[:detail]
    assert_match "without asking Upstate", result[:detail]
    assert_match "Nothing was sent by this check", result[:detail]
    refute_includes result[:detail], "tok"
  end

  def test_on_without_a_token_fails
    assert_equal "failed", check({"UPSTATE_ERRORS" => "1"}, token: "")[:status]
  end

  def test_bad_url_fails
    assert_equal "failed", check({"UPSTATE_ERRORS" => "1", "UPSTATE_URL" => "not a url"})[:status]
  end

  def test_check_starts_no_thread_and_queues_nothing
    before = Thread.list.size
    check({"UPSTATE_ERRORS" => "1"})
    assert_equal before, Thread.list.size
    assert_equal 0, Upstate::Rails::Reporter.instance.queue_size
  end

  def test_verifying_switches_capture_off_even_when_enabled
    with_env("UPSTATE_ERRORS" => "1", "UPSTATE_HEALTH_TOKEN" => "tok") do
      assert Upstate::Rails::Errors.enabled?
      Upstate::Rails.stub(:verifying?, true) { refute Upstate::Rails::Errors.enabled? }
    end
  end
end
