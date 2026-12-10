# frozen_string_literal: true

require "test_helper"
require "zlib"
require "stringio"

class ScrubberTest < Minitest::Test
  def scrub(text, filters: nil) = filters ? Upstate::Rails::Scrubber.message(text, filters: filters) : Upstate::Rails::Scrubber.message(text)

  def test_filters_key_value_shapes_with_rails_filter_parameters
    out = scrub(%(password=hunter2 "api_key":"abcd 1234" token: xyz secret => 'sh h' :auth=>"q"), filters: [:password, :api_key, :token, :secret, :auth])
    refute_match(/hunter2|abcd|xyz|sh h|"q"/, out)
    assert_equal 5, out.scan("[FILTERED]").size
  end

  def test_honours_application_filter_parameters
    ::Rails.application.config.filter_parameters << :ssn_number
    out = scrub("bad ssn_number=123-45-6789 for user")
    refute_includes out, "123-45"
  ensure
    ::Rails.application.config.filter_parameters.delete(:ssn_number)
  end

  def test_masks_credential_shaped_text
    corpus = [
      "Authorization: Bearer abcdef1234567890abcdef",
      "connect postgres://admin:s3cr3tpass" + "@" + "db.internal:5432/app failed",
      "mail #{["bob", "example.com"].join("@")} refused",
      "jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r",
      "stripe #{"sk_" + "live_51H8abcdefghijkl"} declined",
      "key AKIAIOSFODNN7EXAMPLE",
      "ghp_" + "abcdefghijklmnopqrstuvwxyz0123456789",
      "card 4242 4242 4242 4242 invalid",
      "digest 5d41402abc4b2a76b9719d911017c592a1b2c3d4",
      "blob dGhpcyBpcyBhIHNlY3JldCB2YWx1ZQ12345678"
    ]
    corpus.each do |text|
      out = scrub(text)
      assert_includes out, "[FILTERED]", text
      refute_match(/s3cr3tpass|bob@|4242 4242|AKIAIOS|5d41402a|dGhpcyBp|live_51H8|ghp_abc|abcdef1234567890/, out, text)
    end
  end

  def test_anchored_regexp_filters_keep_their_anchors
    out = scrub("password=hunter2 other_password=keepme", filters: [/\Apassword\z/])
    refute_includes out, "hunter2"
    assert_includes out, "keepme"
  end

  def test_long_and_unterminated_quoted_values_are_redacted_whole
    long = "a b " * 300
    refute_match(/a b/, scrub(%(password="#{long}" tail), filters: [:password]).sub("tail", ""))
    out = scrub(%(password="never closed secret words), filters: [:password])
    refute_match(/never|secret|words/, out)
    refute_match(/hunter|secret/, scrub("x=password=hunter2", filters: [:password]))
  end

  def test_whole_values_with_spaces_are_redacted_in_plain_and_escaped_json
    f = [:password, :secret]
    [
      '{"password":"alpha beta gamma"} tail',
      '{"password":"alpha \"beta gamma\" delta"} tail',
      '{\"password\":\"alpha beta gamma\"} tail',
      '{\"user\":\"bob\",\"secret\":\"alpha \\\"beta\\\" gamma\"} tail',
      '{\"password\":\"alpha \\\\ beta gamma\"} tail',
      '{\\\"password\\\":\\\"alpha beta gamma\\\"} tail',
      '{\\\"password\\\":\\\"alpha \\\\\\\"beta gamma\\\\\\\" delta\\\"} tail'
    ].each do |message|
      out = scrub(message, filters: f)
      refute_match(/alpha|beta|gamma|delta/, out, message)
      assert_includes out, "[FILTERED]", message
      assert_includes out, "tail", message unless message.include?('\\\"password')
    end
    assert_includes scrub('{\"user\":\"bob\",\"secret\":\"x y\"}', filters: f), "bob"
  end

  def test_redacts_across_any_separator_whitespace_and_short_credentials
    filters = [:password]
    ["password=    hunter2", "password    =hunter2", %("password"  :   "hunter2")].each do |text|
      refute_includes scrub(text, filters: filters), "hunter2", text
    end
    refute_includes scrub("Authorization: Basic dTpw"), "dTpw"
    refute_includes scrub("Bearer abc"), "abc"
  end

  def test_filtered_structured_values_are_redacted_whole
    refute_match(/hunter2|swordfish/, scrub(%({"password":["hunter2","swordfish"],"x":1}), filters: [:password]))
    refute_match(/hunter2|swordfish/, scrub(%(:password=>{a: "hunter2", b: "swordfish"}), filters: [:password]))
  end

  def test_escaped_json_keys_and_default_filters_still_apply
    refute_includes scrub(%(body {\\"password\\":\\"hunter2\\"}), filters: [:password]), "hunter2"
    ::Rails.application.config.filter_parameters << ->(_k, _v) {}
    refute_includes scrub("secret=hunter2"), "hunter2" # default filter although the app lists only a proc
    ::Rails.application.config.filter_parameters << :unrelated
    refute_includes scrub("api_token=hunter2"), "hunter2"
  ensure
    ::Rails.application.config.filter_parameters.pop(2)
  end

  def test_keeps_ordinary_text
    assert_equal "Couldn't find Post with 'id'=7", scrub("Couldn't find Post with 'id'=7", filters: [:password])
  end

  def test_cuts_at_one_kilobyte_on_a_character_boundary_and_strips_control_characters
    out = scrub(("é" * 2000) + "\u0007")
    assert_operator out.bytesize, :<=, 1024
    assert out.valid_encoding?
    refute_match(/[\u0000-\u0008]/, scrub("a\u0000b\u0007c\nd\te"))
    assert_equal "a b c\nd\te", scrub("a\u0000b\u0007c\nd\te")
  end

  def test_pathological_input_is_fast
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    scrub(("a=" * 4000) + ("x" * 9000))
    scrub(%("password" ) * 2000, filters: [:password])
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.0
  end

  def test_frames_are_relative_collapse_gems_and_flag_in_app
    root = "/srv/app"
    app = Upstate::Rails::Scrubber.frame("/srv/app/app/models/post.rb", 12, "publish", root: root)
    assert_equal({"path" => "app/models/post.rb", "in_app" => true, "line" => 12, "fn" => "publish"}, app)
    gem = Upstate::Rails::Scrubber.frame("/srv/app/vendor/bundle/ruby/3.3.0/gems/rack-3.0.1/lib/rack.rb", 3, "call", root: root)
    assert_equal ["gem:rack", false], [gem["path"], gem["in_app"]]
    assert_equal "ruby:net/http.rb", Upstate::Rails::Scrubber.frame("/usr/lib/ruby/3.3.0/net/http.rb", 1, "x", root: root)["path"]
  end

  def test_user_agent_is_classified_never_raw
    assert_equal "bot", Upstate::Rails::Scrubber.user_agent_class("Googlebot/2.1")
    assert_equal "mobile", Upstate::Rails::Scrubber.user_agent_class("Mozilla/5.0 (iPhone)")
    assert_equal "browser", Upstate::Rails::Scrubber.user_agent_class("Mozilla/5.0 Chrome/1")
    assert_nil Upstate::Rails::Scrubber.user_agent_class(nil)
  end
end

class ErrorsTest < Minitest::Test
  class Boom < StandardError; end

  class FakeJob
    def enqueued_at = (Time.now.utc - 2).iso8601
  end

  def setup
    Upstate::Rails::Reporter.reset!
    Upstate::Rails::Errors.reset_for_tests!
    @config = Upstate::Rails.config
    @sent = []
    Upstate::Rails::Reporter.instance_variable_set(:@instance, Upstate::Rails::Reporter.new(sender: ->(_) { @sent << 1; [202, {}, nil] }, thread: false))
    @saved = [@config.instance_variable_get(:@errors), @config.ignore_exceptions]
    @config.errors = true
    @env = {"UPSTATE_HEALTH_TOKEN" => "tok_test_value"}
  end

  def teardown
    @config.errors = @saved[0]
    @config.ignore_exceptions = @saved[1]
    Upstate::Rails::Reporter.reset!
    assert_empty @sent, "capture tests must stay offline"
  end

  def raised(message = "boom")
    raise Boom, message
  rescue Boom => e
    e
  end

  def captured(&block)
    sent = []
    reporter = Upstate::Rails::Reporter.instance
    reporter.instance_variable_set(:@queue, sent)
    reporter.stop
    block.call
    sent
  end

  def test_off_by_default_captures_nothing
    @config.errors = nil
    with_env(@env.merge("UPSTATE_ERRORS" => nil)) do
      refute Upstate::Rails::Errors.capture(raised, kind: "request")
      assert_equal 0, Upstate::Rails::Reporter.instance.queue_size
    end
  end

  def test_flag_from_environment_variable
    @config.errors = nil
    with_env(@env.merge("UPSTATE_ERRORS" => "1")) { assert Upstate::Rails.config.errors? }
    with_env("UPSTATE_ERRORS" => "0") { refute Upstate::Rails.config.errors? }
  end

  def test_the_switch_is_on_off_or_auto
    @config.errors = nil
    {nil => :auto, "" => :auto, "maybe" => :auto, "1" => :on, "true" => :on, "0" => :off, "false" => :off}.each do |value, mode|
      with_env("UPSTATE_ERRORS" => value) { assert_equal mode, @config.errors_mode, value.inspect }
    end
    @config.errors = true
    assert_equal :on, @config.errors_mode
    @config.errors = false
    assert_equal :off, @config.errors_mode
    with_env("UPSTATE_ERRORS" => "1") { assert_equal :off, @config.errors_mode }
  end

  def test_needs_the_health_token
    with_env("UPSTATE_HEALTH_TOKEN" => nil) { refute Upstate::Rails::Errors.capture(raised, kind: "request") }
  end

  def test_request_id_with_dots_colons_and_up_to_128_chars_links_to_its_error
    with_env(@env) do
      [["svc.a:req-1", true], ["r" * 128, true], ["r" * 129, false], ["has space", false]].each do |rid, kept|
        env = Rack::MockRequest.env_for("/posts", "action_dispatch.request_id" => rid)
        ctx = Upstate::Rails::Errors.request_context(env, raised("x"))
        assert_equal(kept ? rid : nil, ctx["request_id"], rid)
      end
    end
  end

  def test_builds_a_contract_shaped_request_item
    with_env(@env) do
      env = Rack::MockRequest.env_for("/posts/9?token=secret", "HTTP_USER_AGENT" => "Mozilla/5.0 Chrome/1", "action_dispatch.route_uri_pattern" => "/posts/:id(.:format)", "action_dispatch.request_id" => "req-abc")
      assert Upstate::Rails::Errors.capture(raised("Couldn't find Post password=hunter2"), kind: "request", env: env)
      item = Upstate::Rails::Reporter.instance.send(:take_batch).first.first
      assert_equal %w[at class context frames kind message], item.keys.sort
      assert_equal "request", item["kind"]
      assert_equal "ErrorsTest::Boom", item["class"]
      assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/, item["at"])
      refute_includes item["message"], "hunter2"
      assert_equal "/posts/:id", item["context"]["route"]
      assert_equal "browser", item["context"]["user_agent_class"]
      assert_equal 500, item["context"]["status"]
      assert_equal "req-abc", item["context"]["request_id"]
      refute_includes JSON.generate(item), "secret"
      refute_includes JSON.generate(item), "/posts/9"
      assert_operator item["frames"].size, :>, 0
      assert_equal true, item["frames"].first["in_app"] == true || item["frames"].first["in_app"] == false
    end
  end

  def test_job_error_context_has_class_and_wait_but_no_arguments_or_queue
    with_env(@env) do
      Upstate::Rails::Errors.install!
      job = FakeJob.new
      ActiveSupport::Notifications.instrument("perform_start.active_job", job: job)
      at_start = job.instance_variable_get(:@upstate_queue_wait_ms)
      sleep 0.3 # time spent running must not count as queue wait
      Upstate::Rails::Errors.capture(raised, kind: "job", job: job)
      item = Upstate::Rails::Reporter.instance.send(:take_batch).first.first
      assert_equal "job", item["kind"]
      assert_equal "ErrorsTest::FakeJob", item["context"]["worker"]
      assert_equal at_start, item["context"]["queue_wait_ms"]
      assert_operator at_start, :>=, 1900
      assert_equal %w[queue_wait_ms worker], item["context"].keys.sort
    end
  end

  def test_queue_wait_accepts_time_enqueued_at
    job = Class.new { def enqueued_at = Time.now.utc - 3 }.new
    Upstate::Rails::Errors.note_start(job)
    assert_operator job.instance_variable_get(:@upstate_queue_wait_ms), :>=, 2900
  end

  def test_capture_returns_false_when_the_rate_cap_drops_the_item
    with_env(@env) do
      201.times { |i| Upstate::Rails::Errors.capture(Boom.new("e#{i}"), kind: "request") }
      refute Upstate::Rails::Errors.capture(Boom.new("one more"), kind: "request")
    end
  end

  def test_same_exception_is_reported_once
    with_env(@env) do
      e = raised
      assert Upstate::Rails::Errors.capture(e, kind: "job", job: FakeJob.new)
      refute Upstate::Rails::Errors.capture(e, kind: "request")
      assert_equal 1, Upstate::Rails::Reporter.instance.queue_size
    end
  end

  def test_client_errors_and_ignored_classes_are_left_out
    with_env(@env) do
      refute Upstate::Rails::Errors.capture(ActionController::RoutingError.new("No route"), kind: "request")
      refute Upstate::Rails::Errors.capture(ActiveRecord::RecordNotFound.new("x"), kind: "request")
      @config.ignore_exceptions = ["ErrorsTest::Boom"]
      refute Upstate::Rails::Errors.capture(raised, kind: "request")
    end
  end

  def test_subscriber_reports_unhandled_and_handled_errors_only_at_error_severity
    with_env(@env) do
      sub = Upstate::Rails::Errors::Subscriber.new
      sub.report(raised("a"), handled: true, severity: :warning, context: {}, source: "application")
      assert_equal 0, Upstate::Rails::Reporter.instance.queue_size
      sub.report(raised("b"), handled: true, severity: :error, context: {}, source: "application")
      sub.report(raised("c"), handled: false, severity: :error, context: {}, source: "application.active_job")
      batch = Upstate::Rails::Reporter.instance.send(:take_batch).first
      assert_equal %w[request job], batch.map { |i| i["kind"] }
    end
  end

  def test_middleware_records_and_reraises_and_passes_clean_requests
    with_env(@env) do
      ok = Upstate::Rails::Errors::Middleware.new(->(_) { [200, {}, ["ok"]] })
      assert_equal 200, ok.call({}).first
      bad = Upstate::Rails::Errors::Middleware.new(->(_) { raise Boom, "x" })
      assert_raises(Boom) { bad.call(Rack::MockRequest.env_for("/")) }
      assert_equal 1, Upstate::Rails::Reporter.instance.queue_size
    end
  end

  def test_capture_never_raises_into_the_app
    with_env(@env) do
      Upstate::Rails::Scrubber.stub(:frames, ->(*) { raise "scrub bug" }) do
        refute Upstate::Rails::Errors.capture(raised, kind: "request")
      end
    end
  end

  def test_active_job_failures_are_captured_through_notifications
    with_env(@env) do
      Upstate::Rails::Errors.install!
      job = FakeJob.new
      ActiveSupport::Notifications.instrument("retry_stopped.active_job", job: job, error: raised("job died"))
      item = Upstate::Rails::Reporter.instance.send(:take_batch).first.first
      assert_equal "job", item["kind"]
    end
  end

  def test_nothing_is_captured_while_verifying
    with_env(@env) do
      Upstate::Rails.stub(:verifying?, true) do
        refute Upstate::Rails::Errors.capture(raised, kind: "request")
      end
    end
  end

  def test_overhead_is_small
    with_env(@env) do
      e = raised
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      200.times { Upstate::Rails::Errors.build(e, "request", nil, nil) }
      per_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000 / 200
      assert_operator per_ms, :<, 5.0, "building one error item took #{per_ms}ms"

      app = Upstate::Rails::Errors::Middleware.new(->(_) { [200, {}, []] })
      @config.errors = nil
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      20_000.times { app.call({}) }
      assert_operator (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started), :<, 1.0
    end
  end
end

class ErrorsWiringTest < Minitest::Test
  def test_middleware_sits_inside_debug_exceptions_and_config_is_exposed
    names = DummyApp.middleware.map(&:name)
    assert_equal names.index("ActionDispatch::DebugExceptions") + 1, names.index("Upstate::Rails::Errors::Middleware")
    assert_same Upstate::Rails.config, DummyApp.config.upstate
  end

  def test_health_payload_is_unchanged_by_the_error_reporter
    _status, body = Upstate::Rails::Health.call
    assert_equal 1, body[:schema]
    refute body.key?(:errors)
  end
end
