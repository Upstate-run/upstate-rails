# frozen_string_literal: true

require "test_helper"
require "zlib"
require "stringio"

class TracingTest < Minitest::Test
  Perf = Upstate::Rails::Performance
  Tracing = Upstate::Rails::Tracing
  SECRET = "test-secret-do-not-use-0123456789"
  Response = Struct.new(:status, :headers, :body)

  def setup
    @saved = [ENV["UPSTATE_HEALTH_TOKEN"], Upstate::Rails.config.instance_variable_get(:@errors), Upstate::Rails.config.role,
      Upstate::Rails.config.trace_rate_floor, Upstate::Rails.config.trace_propagate_hosts]
    ENV["UPSTATE_HEALTH_TOKEN"] = "tok_test_value"
    Upstate::Rails.config.errors = nil
    Upstate::Rails.config.role = "web"
    @calls = []
    @responses = []
    sender = lambda do |gz|
      @calls << JSON.parse(Zlib::GzipReader.new(StringIO.new(gz)).read)
      r = @responses.shift || Response.new(202, {}, nil)
      [r.status, r.headers, r.body]
    end
    Upstate::Rails::Reporter.instance_variable_set(:@instance, Upstate::Rails::Reporter.new(sender: sender, thread: false))
    Tracing.discard!
    Tracing.instance_variable_set(:@forced_count, 0)
    Tracing.instance_variable_set(:@partial_count, 0)
    turn_on(rate: 0.1)
  end

  def teardown
    Tracing.apply(nil)
    Tracing.discard!
    Thread.current[Tracing::KEY] = nil
    Thread.current[Tracing::ORIGIN] = nil
    token, errors, role, floor, hosts = @saved
    ENV["UPSTATE_HEALTH_TOKEN"] = token
    Upstate::Rails.config.errors = errors
    Upstate::Rails.config.role = role
    Upstate::Rails.config.trace_rate_floor = floor
    Upstate::Rails.config.trace_propagate_hosts = hosts
    Upstate::Rails.unsubscribe!
    Upstate::Rails::Reporter.reset!
  end

  def turn_on(rate: 0.1, kid: "k1", secret: SECRET, **extra)
    Tracing.apply({"rate" => rate, "kid" => kid, "secret" => secret}.merge(extra.transform_keys(&:to_s)))
  end

  def request_for(headers = {}, request_id: "req-16")
    env = Rack::MockRequest.env_for("/posts", headers)
    env["action_dispatch.request_id"] = request_id
    ActionDispatch::Request.new(env)
  end

  def token(exp: Time.now.to_i + 600, kid: "k1", secret: SECRET, nonce: "AAAAAAAAAAAAAAAAAAAAAA")
    mac = OpenSSL::HMAC.hexdigest("SHA256", secret, "force-trace\n#{kid}\n#{exp}\n#{nonce}")
    "ft1.#{kid}.#{exp}.#{nonce}.#{mac}"
  end

  def inbound(request_id, span: "00f067aa0ba902b7", kid: "k1", secret: SECRET)
    {"HTTP_TRACEPARENT" => "00-#{Tracing.trace_id(request_id)}-#{span}-01",
     "HTTP_TRACESTATE" => "other=1,upstate=#{kid}.#{Tracing.signature(secret, request_id)}"}
  end

  def steps = Tracing.take_section&.fetch("steps") || []

  # --- the keep algorithm and the token, against the contract's test vectors

  def test_keep_vectors
    {"req-16" => 0.010764176624381339, "req-7f3a9c1e" => 0.8376001986406283, "F8z2Kq0a-ch-0001" => 0.3000594857286759}.each do |id, expected|
      assert_in_delta expected, Tracing.position(SECRET, id), 1e-15
    end
    assert_equal "02c170ea91f12103d1c87b932f92605243535913abe8f1165a26177ac70fae5e", OpenSSL::HMAC.hexdigest("SHA256", SECRET, "req-16")
    assert_equal "b0fd0295a059606f78625751a9275c48", Tracing.trace_id("req-7f3a9c1e")
  end

  def test_keep_decision_follows_the_rate
    keys = Tracing.keys
    assert_equal [:sampled, nil], Tracing.decide("req-16", keys: keys)
    assert_nil Tracing.decide("req-7f3a9c1e", keys: keys)
    turn_on(rate: 0.9)
    assert_equal [:sampled, nil], Tracing.decide("req-7f3a9c1e")
    turn_on(rate: 0.0)
    assert_nil Tracing.decide("req-16")
    turn_on(rate: 1)
    assert_equal [:sampled, nil], Tracing.decide("F8z2Kq0a-ch-0001")
  end

  def test_local_floor_raises_the_rate_and_never_lowers_it
    Upstate::Rails.config.trace_rate_floor = 0.5
    assert_equal :sampled, Tracing.decide("F8z2Kq0a-ch-0001")&.first
    Upstate::Rails.config.trace_rate_floor = 0.0
    turn_on(rate: 0.9)
    Upstate::Rails.config.trace_rate_floor = 0.01
    assert_equal :sampled, Tracing.decide("req-7f3a9c1e")&.first
  end

  def test_token_vector
    keys = Tracing.keys
    known = "ft1.k1.1800000000.AAAAAAAAAAAAAAAAAAAAAA.622b9de6812338889eed8df85dc7f4e89ad7d7403ae0857cf5107023a79e9f4b"
    assert Tracing.valid_token?(keys, known, now: 1_800_000_000)
    assert Tracing.valid_token?(keys, known, now: 1_800_000_000 + 60)
    assert Tracing.valid_token?(keys, known, now: 1_800_000_000 - 3660)
    refute Tracing.valid_token?(keys, known, now: 1_800_000_000 + 3661), "expired"
    refute Tracing.valid_token?(keys, known, now: 1_800_000_000 - 3661), "too far ahead"
    refute Tracing.valid_token?(keys, known.sub("622b", "722b"), now: 1_800_000_000)
    refute Tracing.valid_token?(keys, known.sub("ft1.k1", "ft1.k2"), now: 1_800_000_000)
    refute Tracing.valid_token?(keys, "#{known}.x", now: 1_800_000_000)
    refute Tracing.valid_token?(keys, known.sub("ft1", "ft2"), now: 1_800_000_000)
  end

  def test_token_forces_within_budget_and_ignored_beyond_it
    assert_equal [:forced, nil], Tracing.decide("req-7f3a9c1e", token: token)
    assert_nil Tracing.decide("req-7f3a9c1e", token: "ft1.junk")
    Tracing.instance_variable_set(:@forced_count, 0)
    Tracing.instance_variable_set(:@forced_minute, Time.now.to_i / 60)
    60.times { Tracing.decide("req-7f3a9c1e", token: token) }
    assert_nil Tracing.decide("req-7f3a9c1e", token: token), "61st token trace in a minute is ignored"
  end

  # --- the signed decision

  def test_valid_decision_is_honoured_below_the_rate_and_with_the_previous_key
    turn_on(rate: 0.0)
    h = inbound("req-7f3a9c1e")
    assert_equal [:inherited, "00f067aa0ba902b7"], Tracing.decide("req-7f3a9c1e", traceparent: h["HTTP_TRACEPARENT"], tracestate: h["HTTP_TRACESTATE"])
    turn_on(rate: 0.0, kid: "k2", secret: "another-secret-0123456789abcdefghij", previous: [{"kid" => "k1", "secret" => SECRET}])
    assert_equal :inherited, Tracing.decide("req-7f3a9c1e", traceparent: h["HTTP_TRACEPARENT"], tracestate: h["HTTP_TRACESTATE"])&.first
  end

  def test_forged_or_malformed_decisions_are_ignored
    turn_on(rate: 0.0)
    id = "req-7f3a9c1e"
    good = inbound(id)
    decide = ->(tp, ts) { Tracing.decide(id, traceparent: tp, tracestate: ts) }
    assert_nil decide.call(good["HTTP_TRACEPARENT"], good["HTTP_TRACESTATE"].sub("upstate=k1.", "upstate=k1.0"))
    assert_nil decide.call(good["HTTP_TRACEPARENT"], inbound(id, secret: "wrong-secret-wrong-secret-wrong-")["HTTP_TRACESTATE"])
    assert_nil decide.call(good["HTTP_TRACEPARENT"], inbound(id, kid: "k9")["HTTP_TRACESTATE"])
    assert_nil decide.call(good["HTTP_TRACEPARENT"].sub(/-01\z/, "-00"), good["HTTP_TRACESTATE"])
    assert_nil decide.call("00-#{Tracing.trace_id("other")}-00f067aa0ba902b7-01", good["HTTP_TRACESTATE"])
    assert_nil decide.call("00-#{Tracing.trace_id(id)}-#{"0" * 16}-01", good["HTTP_TRACESTATE"])
    assert_nil decide.call(good["HTTP_TRACEPARENT"], nil)
    assert_nil decide.call(nil, good["HTTP_TRACESTATE"])
    assert_nil Tracing.decide("a b", traceparent: good["HTTP_TRACEPARENT"], tracestate: good["HTTP_TRACESTATE"]), "unusable request id"
    assert_nil Tracing.decide(nil)
    assert_nil Tracing.decide("x" * 129)
  end

  def test_off_without_a_key_or_with_a_response_without_trace
    Tracing.apply(nil)
    assert_nil Tracing.keys
    refute Tracing.enabled?
    assert_nil Tracing.decide("req-16", keys: Tracing.keys)
    turn_on
    assert Tracing.enabled?
    Tracing.apply({"rate" => 0.5}) # no kid or secret: nothing can be verified
    assert_nil Tracing.keys
    turn_on
    Upstate::Rails.config.trace = false
    refute Tracing.enabled?
  ensure
    Upstate::Rails.config.trace = nil
  end

  def test_keys_never_show_the_secret
    refute_includes Tracing.keys.inspect, SECRET
    refute_includes Tracing.keys.to_s, SECRET
  end

  def test_settings_answer_applies_the_trace_block_and_401_turns_it_off
    Tracing.apply(nil)
    settings = Upstate::Rails::Settings.new(thread: false, fetcher: -> {})
    settings.send(:apply, [200, {"errors" => "counts", "trace" => {"rate" => 0.25, "kid" => "k3a9f01c", "secret" => "s" * 43, "max_steps" => 50}}])
    assert_in_delta 0.25, Tracing.keys.rate
    settings.send(:apply, [500, nil])
    assert Tracing.keys, "a failed poll keeps the last block"
    settings.send(:apply, [200, {"errors" => "counts"}])
    assert_nil Tracing.keys, "an answer without trace is off"
    settings.send(:apply, [200, {"errors" => "counts", "trace" => {"rate" => 1, "kid" => "k1", "secret" => SECRET}}])
    settings.send(:apply, [403, nil])
    assert_nil Tracing.keys
    settings.send(:apply, [200, {"errors" => "off", "trace" => {"rate" => 1, "kid" => "k1", "secret" => SECRET}}])
    assert_nil Tracing.keys, "off while Error reporting is off"
  ensure
    settings&.stop
  end

  # --- requests, steps and privacy

  def run_request(headers: {}, request_id: "req-16", error: false, queries: [], **finish)
    request = request_for(headers, request_id: request_id)
    Tracing.start_request(request)
    ctx = Tracing.current
    queries.each do |sql|
      ctx&.sql_start
      ctx&.sql_finish(sql, :postgres)
    end
    yield ctx if block_given?
    Tracing.finish_request(name: "PostsController#show", duration_ms: 200.4, error: error, error_class: error ? "NoMethodError" : nil, sampled: false, **finish)
    ctx
  end

  MORE_TEXT_SQL = "SELECT cafe\u00e9 FROM users WHERE name = 'a' AND id = 7"

  def query_steps_for(sql)
    run_request(headers: inbound("req-more"), queries: [sql])
    steps.select { |s| s["kind"] == "query" }
  end

  def test_withheld_query_step_names_its_reason_and_default_stays_strict
    step = query_steps_for(MORE_TEXT_SQL).first
    assert_equal "[query withheld]", step["name"]
    assert_equal "unclear_quoting", step["withheld"]
    refute step.key?("shown_more")
  end

  def test_project_switch_shows_more_query_text_and_says_so
    turn_on(more_query_text: true)
    step = query_steps_for(MORE_TEXT_SQL).first
    assert_equal "SELECT cafe\u00e9 FROM users WHERE name = ? AND id = ?", step["name"]
    assert_equal "project", step["shown_more"]
    refute step.key?("withheld")
  end

  def test_app_config_switch_shows_more_query_text_and_wins_the_label
    Upstate::Rails.config.trace_more_query_text = true
    turn_on(more_query_text: true)
    assert_equal "app", query_steps_for(MORE_TEXT_SQL).first["shown_more"]
  ensure
    Upstate::Rails.config.trace_more_query_text = nil
  end

  def test_a_statement_the_default_rule_already_shows_carries_no_flag_when_loose
    turn_on(more_query_text: true)
    step = query_steps_for("SELECT * FROM posts WHERE id = 42").first
    assert_equal "SELECT * FROM posts WHERE id = ?", step["name"]
    refute step.key?("shown_more")
  end

  def test_looser_rule_still_withholds_what_it_cannot_make_safe
    turn_on(more_query_text: true)
    assert_equal "not_a_query", query_steps_for("SET application_name = 'x'").first["withheld"]
    assert_equal "multiple_statements", query_steps_for("SELECT 1; SELECT 2").first["withheld"]
    ["SELECT [a'b], 'clinical notes'", "SELECT 'a' -- it's 'clinical notes'"].each do |sql|
      %i[postgres postgres_scs mysql sqlite].each do |dialect|
        text, = Perf.step_text(sql, dialect, :app)
        refute_match(/clinical/, text, "#{dialect}: #{sql}")
      end
    end
    dollar = query_steps_for("SELECT foo$a$, 'x$a$ secret notes'").first
    assert_equal "[query withheld]", dollar["name"]
    assert_equal "[query withheld]", Perf.step_text("SELECT foo$a$, 'x$a$ secret notes'", :postgres_scs, :app)[0]
    assert_equal "[query withheld]", Perf.step_text("SELECT foo$a$, 'x$a$ secret notes'", :mysql, :app)[0]
    escaped = query_steps_for("SELECT * FROM t WHERE a = 'x' AND b = E'x\\'secret'").first
    assert_equal "[query withheld]", escaped["name"]
    refute_match(/secret/, JSON.generate(escaped))
    scs = Perf.step_text("SELECT * FROM t WHERE b = E'x\\'secret'", :postgres_scs, :project)
    assert_equal ["[query withheld]", "unclear_quoting", nil], scs
    shown = Perf.step_text("SELECT caf\u00e9 FROM t WHERE b = 'a\\b'", :postgres_scs, :app)
    assert_equal ["SELECT caf\u00e9 FROM t WHERE b = ?", nil, :app], shown
  end

  def test_untraced_request_makes_a_decision_and_nothing_else
    ctx = run_request(request_id: "req-7f3a9c1e", queries: ["SELECT 1"])
    assert_nil ctx
    assert_empty steps
    assert_nil Tracing.current
    assert_nil Thread.current[Tracing::ORIGIN]
  end

  def test_request_step_carries_the_final_status
    turn_on(rate: 1.0)
    run_request(status: 200)
    assert_equal 200, steps.first["status"]
  end

  def test_sampled_404_is_not_sent_but_sampled_200_and_500_are
    turn_on(rate: 1.0)
    ctx = run_request(status: 404, queries: ["SELECT 1"])
    assert_equal :sampled, ctx.reason
    assert_empty steps
    run_request(status: 200)
    assert_equal [200], steps.map { |s| s["status"] }
    run_request(status: 500, error: true)
    assert_equal [500], steps.map { |s| s["status"] }
  end

  def test_forced_and_inherited_404_are_sent
    turn_on(rate: 0.0)
    run_request(headers: {"HTTP_X_UPSTATE_TRACE" => token}, status: 404)
    assert_equal [404], steps.map { |s| s["status"] }
    run_request(headers: inbound("req-16"), status: 404)
    assert_equal [404], steps.map { |s| s["status"] }
  end

  def test_notifications_forward_status_and_drop_a_sampled_404
    turn_on(rate: 1.0)
    Upstate::Rails.attach_tracing!
    Upstate::Rails.subscribe!
    request = request_for
    ActiveSupport::Notifications.instrument("start_processing.action_controller", request: request)
    ActiveSupport::Notifications.instrument("process_action.action_controller", controller: "PostsController", action: "show", status: 404, request: request) {}
    assert_empty steps

    request = request_for(request_id: "req-17")
    ActiveSupport::Notifications.instrument("start_processing.action_controller", request: request)
    ActiveSupport::Notifications.instrument("process_action.action_controller", controller: "PostsController", action: "show", status: 200, request: request) {}
    assert_equal [200], steps.map { |s| s["status"] }
  end

  def test_a_not_found_without_a_payload_status_counts_as_404
    turn_on(rate: 1.0)
    Upstate::Rails.attach_tracing!
    Upstate::Rails.subscribe!
    raised = ["ActiveRecord::RecordNotFound", "x"]
    request = request_for
    ActiveSupport::Notifications.instrument("start_processing.action_controller", request: request)
    ActiveSupport::Notifications.instrument("process_action.action_controller", controller: "PostsController", action: "show", exception: raised, request: request) {}
    assert_empty steps

    request = request_for({"HTTP_X_UPSTATE_TRACE" => token}, request_id: "req-17")
    ActiveSupport::Notifications.instrument("start_processing.action_controller", request: request)
    ActiveSupport::Notifications.instrument("process_action.action_controller", controller: "PostsController", action: "show", exception: raised, request: request) {}
    assert_equal [404], steps.map { |s| s["status"] }
  end

  def test_a_template_error_wrapping_not_found_counts_as_404
    turn_on(rate: 1.0)
    Upstate::Rails.attach_tracing!
    Upstate::Rails.subscribe!
    wrapped = begin
      begin
        raise ActiveRecord::RecordNotFound
      rescue
        raise ActionView::Template::Error.new(Object.new)
      end
    rescue ActionView::Template::Error => e
      e
    end
    request = request_for
    ActiveSupport::Notifications.instrument("start_processing.action_controller", request: request)
    ActiveSupport::Notifications.instrument("process_action.action_controller", controller: "PostsController", action: "show", exception: ["ActionView::Template::Error", "x"], exception_object: wrapped, request: request) {}
    assert_empty steps
  end

  def test_forcing_a_sampled_request_keeps_its_404
    turn_on(rate: 1.0)
    ctx = run_request(status: 404) { Tracing.force_trace! }
    assert_equal :forced, ctx.reason
    assert_equal [404], steps.map { |s| s["status"] }
  end

  def test_traced_request_sends_request_and_normalised_query_steps
    ctx = run_request(headers: inbound("req-16"), error: true, queries: ["SELECT * FROM posts WHERE id = 42 AND name = 'secret'", "SELECT * FROM users WHERE email = 'a@b.c' \\ x"])
    sent = steps
    root, *children = sent
    assert_equal "request", root["kind"]
    assert_equal ctx.span_id, root["span_id"]
    assert_equal "00f067aa0ba902b7", root["parent_span_id"]
    assert_equal "full", root["journey"]
    assert_equal true, root["error"]
    assert_equal "NoMethodError", root["error_class"]
    assert_equal 0, root["dropped"]
    assert_equal Tracing.trace_id("req-16"), root["trace_id"]
    assert_equal "SELECT * FROM posts WHERE id = ? AND name = ?", children.first["name"]
    assert_equal "[query withheld]", children.last["name"], "the existing normaliser's gates stay fail-closed"
    assert(children.all? { |s| s["parent_span_id"] == root["span_id"] && s["kind"] == "query" })
    assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/, root["at"])
    refute_match(/secret|a@b/, JSON.generate(sent))
    assert_equal sent.map { |s| s["span_id"] }.uniq.size, sent.size
  end

  def test_sampled_and_token_requests_are_traced
    assert run_request(request_id: "req-16")
    assert run_request(request_id: "req-7f3a9c1e", headers: {"HTTP_X_UPSTATE_TRACE" => token})
    refute run_request(request_id: "req-7f3a9c1e", headers: {"HTTP_X_UPSTATE_TRACE" => "ft1.bad"})
  end

  def test_follow_param_forces_a_trace_like_the_header
    follow = lambda do |query, rid|
      env = Rack::MockRequest.env_for("/posts?#{query}")
      env["action_dispatch.request_id"] = rid
      Tracing.start_request(ActionDispatch::Request.new(env))
      Tracing.current
    end

    assert follow.call("a=1&upstate_follow=#{token}", "req-7f3a9c1e")
    refute follow.call("upstate_follow=ft1.bad", "req-7f3a9c1e")
    refute follow.call("a=1", "req-7f3a9c1e")
  end

  def test_follow_param_is_never_recorded_or_logged
    t = token
    run_request(request_id: "req-7f3a9c1e", headers: {"QUERY_STRING" => "upstate_follow=#{t}"})
    recorded = steps
    refute_empty recorded
    refute_match(/#{Regexp.escape(t)}|upstate_follow/, JSON.generate(recorded))
    assert_includes Upstate::Rails::Scrubber::DEFAULT_FILTERS, "upstate_follow"
  end

  def test_follow_code_is_masked_in_rails_request_logs
    code = "ab12"
    env = Rack::MockRequest.env_for("/posts?a=1&upstate_follow=#{code}")
    request = ActionDispatch::Request.new(env.merge("action_dispatch.parameter_filter" => ::Rails.application.env_config["action_dispatch.parameter_filter"]))
    refute_includes request.filtered_path, code
    assert_includes request.filtered_path, "upstate_follow=[FILTERED]"
    assert_includes request.filtered_path, "a=1"
  end

  def test_follow_code_is_masked_in_scrubbed_messages
    out = Upstate::Rails::Scrubber.message("GET /posts?a=1&upstate_follow=ab12 failed")
    refute_includes out, "ab12"
    assert_includes out, "a=1"
  end

  def test_force_trace_adds_a_trace_but_never_removes_one
    refute run_request(request_id: "req-7f3a9c1e") { |ctx| assert_nil ctx }
    request = request_for({}, request_id: "req-7f3a9c1e")
    Tracing.start_request(request)
    assert Upstate::Rails.force_trace!
    ctx = Tracing.current
    assert ctx
    assert Upstate::Rails.force_trace!
    assert_same ctx, Tracing.current
    Tracing.finish_request(name: "PostsController#create", duration_ms: 5, error: false, error_class: nil, sampled: false)
    assert_equal 1, steps.size
    assert_equal false, Upstate::Rails.force_trace!, "outside a request there is nothing to force"
  end

  def test_force_trace_needs_a_usable_request_id
    Tracing.start_request(request_for({}, request_id: "has spaces"))
    assert_equal false, Upstate::Rails.force_trace!
  end

  def test_controller_macro_forces_the_listed_actions
    klass = Class.new(ActionController::Base) { upstate_trace only: [:create] }
    callbacks = klass._process_action_callbacks.select { |c| c.kind == :before }
    assert_equal 1, callbacks.size
  end

  def test_step_cap_keeps_errors_calls_and_slowest_and_counts_the_rest
    turn_on(max_steps: 50)
    run_request(headers: inbound("req-16")) do |ctx|
      60.times { |i| ctx.send(:add, 1, :query, "SELECT #{i} FROM t", :postgres, 1.0, i.to_f, nil, nil) }
      ctx.http("GET api.example.com", 1.0, 1.0, "aaaaaaaaaaaaaaaa", nil)
      ctx.http("GET broken.example.com", 1.0, 0.1, "bbbbbbbbbbbbbbbb", "Errno::ECONNREFUSED")
    end
    sent = steps
    assert_equal 50, sent.size
    assert_equal 62 - 49, sent.first["dropped"]
    names = sent.map { |s| s["name"] }
    assert_includes names, "GET api.example.com"
    assert_includes names, "GET broken.example.com"
    assert(sent.find { |s| s["name"] == "GET broken.example.com" }["error"])
    assert_includes names, "SELECT ? FROM t" # the slowest queries survive
  end

  def test_max_steps_from_settings_lowers_the_cap
    turn_on(max_steps: 5)
    run_request(headers: inbound("req-16"), queries: Array.new(10) { "SELECT 1" })
    assert_equal 5, steps.size
  end

  def test_max_steps_from_settings_is_clamped_to_1000
    settings = Upstate::Rails::Settings.new(thread: false, fetcher: -> {})
    block = {"rate" => 0.25, "kid" => "k3a9f01c", "secret" => "s" * 43}
    settings.send(:apply, [200, {"errors" => "counts", "trace" => block.merge("max_steps" => 500)}])
    assert_equal 500, Tracing.keys.max_steps
    settings.send(:apply, [200, {"errors" => "counts", "trace" => block.merge("max_steps" => 5000)}])
    assert_equal 1000, Tracing.keys.max_steps
  end

  def test_partial_step_for_slow_sample_or_error_of_untraced_request
    request = request_for({}, request_id: "req-7f3a9c1e")
    Tracing.start_request(request)
    Tracing.finish_request(name: "PostsController#show", duration_ms: 900, error: false, error_class: nil, sampled: false)
    assert_empty steps
    Tracing.start_request(request)
    Tracing.finish_request(name: "PostsController#show", duration_ms: 900, error: false, error_class: nil, sampled: true)
    Tracing.start_request(request)
    Tracing.finish_request(name: "PostsController#show", duration_ms: 90, error: true, error_class: "RuntimeError", sampled: false)
    first, second = steps
    assert_equal "partial", first["journey"]
    assert_equal "req-7f3a9c1e", first["request_id"]
    refute first.key?("parent_span_id")
    assert_equal false, first["error"]
    assert_equal "RuntimeError", second["error_class"]
  end

  def test_nothing_is_collected_while_tracing_is_off
    Tracing.apply(nil)
    Tracing.start_request(request_for)
    assert_nil Tracing.current
    Tracing.finish_request(name: "PostsController#show", duration_ms: 900, error: true, error_class: "RuntimeError", sampled: true)
    Tracing.apply({"rate" => 1, "kid" => "k1", "secret" => SECRET})
    assert_empty steps
  end

  def test_buffer_is_bounded
    ctx = Tracing::Context.new("req-16", :sampled, nil, Tracing.keys)
    (Tracing::MAX_BUFFER / 10 + 50).times { Tracing.emit(ctx, :request, "A#b", 1.0, false, nil) }
    assert_operator Tracing.instance_variable_get(:@buffer).size, :<=, Tracing::MAX_BUFFER
  end

  def test_section_is_capped_by_count_and_bytes
    ctx = Tracing::Context.new("req-16", :sampled, nil, Tracing.keys)
    700.times { Tracing.emit(ctx, :request, "A#b", 1.0, false, nil) }
    section = Tracing.take_section
    assert_operator section["steps"].size, :<=, 500
    assert_operator JSON.generate(section).bytesize, :<=, 128 * 1024
    assert Tracing.pending?
  end

  # --- end to end through the Rails notifications

  def test_notifications_trace_a_request_and_a_slow_error_is_partial
    Upstate::Rails.attach_tracing!
    Upstate::Rails.subscribe!
    request = request_for(inbound("req-16"))
    ActiveSupport::Notifications.instrument("start_processing.action_controller", request: request)
    ActiveSupport::Notifications.instrument("sql.active_record", sql: "SELECT * FROM posts WHERE id = 7", name: "Post Load", binds: [], connection: nil) { sleep 0.001 }
    ActiveSupport::Notifications.instrument("sql.active_record", sql: "BEGIN", name: "TRANSACTION", binds: [], connection: nil) {}
    ActiveSupport::Notifications.instrument("process_action.action_controller", controller: "PostsController", action: "show", status: 200, request: request) {}
    sent = steps
    assert_equal %w[request query], sent.map { |s| s["kind"] }
    assert_equal "PostsController#show", sent.first["name"]
    assert_equal "SELECT * FROM posts WHERE id = ?", sent.last["name"]
  ensure
    Upstate::Rails.unsubscribe!
  end

  # --- outbound HTTP

  class FakeBase
    def request(*) = Net::HTTPOK.new("1.1", "200", "OK")
  end

  class FakeHTTP < FakeBase
    include Upstate::Rails::Tracing::NetHTTP
    def initialize(address) = @address = address
    attr_reader :address
  end

  def traced_context
    Thread.current[Tracing::KEY] = Tracing::Context.new("req-16", :sampled, nil, Tracing.keys)
  end

  def test_headers_go_only_to_allowlisted_hosts
    Upstate::Rails.config.trace_propagate_hosts = ["Internal.Example.com"]
    ctx = traced_context
    inside = Net::HTTP::Get.new("/x")
    inside["tracestate"] = "other=1,upstate=old.sig"
    inside["x-upstate-trace"] = "ft1.secret"
    http = RecordingHTTP.new("internal.example.com")
    http.request(inside)
    seen = http.seen.last
    assert_equal "req-16", seen["x-request-id"]
    assert_match(/\A00-#{Tracing.trace_id("req-16")}-\h{16}-01\z/, seen["traceparent"])
    assert_match(/\Aupstate=k1\.\h{64},other=1\z/, seen["tracestate"])
    assert_nil seen["x-upstate-trace"]
    outside = Net::HTTP::Get.new("/x")
    other = RecordingHTTP.new("api.stripe.com")
    other.request(outside)
    assert_equal({"x-request-id" => nil, "traceparent" => nil, "tracestate" => nil, "x-upstate-trace" => nil}, other.seen.last)
    # the span in the outgoing traceparent is the http_out step the downstream parent points at
    Tracing.finish_request(name: "A#b", duration_ms: 1, error: false, error_class: nil, sampled: false)
    out = steps.select { |s| s["kind"] == "http_out" }
    assert_equal ["GET internal.example.com", "GET api.stripe.com"], out.map { |s| s["name"] }
    assert_equal seen["traceparent"].split("-")[2], out.first["span_id"]
    assert_equal [ctx.span_id], out.map { |s| s["parent_span_id"] }.uniq
  end

  def test_no_header_when_the_allowlist_is_empty_or_the_request_is_untraced
    Upstate::Rails.config.trace_propagate_hosts = []
    traced_context
    req = Net::HTTP::Get.new("/x")
    FakeHTTP.new("internal.example.com").request(req)
    assert_nil req["traceparent"]
    Thread.current[Tracing::KEY] = nil
    Upstate::Rails.config.trace_propagate_hosts = ["internal.example.com"]
    req = Net::HTTP::Get.new("/x")
    FakeHTTP.new("internal.example.com").request(req)
    assert_nil req["traceparent"]
  end

  def test_ip_hosts_are_reported_as_ip
    traced_context
    FakeHTTP.new("10.0.0.5").request(Net::HTTP::Get.new("/x"))
    Tracing.finish_request(name: "A#b", duration_ms: 1, error: false, error_class: nil, sampled: false)
    assert_equal "GET [ip]", steps.find { |s| s["kind"] == "http_out" }["name"]
  end

  # --- jobs

  class TraceJob < ActiveJob::Base
    def perform(*) = nil
  end

  class ForcedJob < ActiveJob::Base
    upstate_trace
    def perform(*) = nil
  end

  class ForcedChild < ForcedJob; end

  def test_a_traced_request_gives_its_jobs_the_trace_and_an_untraced_one_adds_nothing
    traced_context
    data = TraceJob.new("arg").serialize
    meta = data["upstate_trace"]
    assert_equal "req-16", meta["request_id"]
    assert_equal ["arg"], data["arguments"]
    assert_match(/\Aupstate=k1\.\h{64}\z/, meta["tracestate"])
    Thread.current[Tracing::KEY] = nil
    refute TraceJob.new("arg").serialize.key?("upstate_trace")
  end

  def test_worker_inherits_a_valid_trace_and_ignores_a_forged_one
    ctx = traced_context
    data = TraceJob.new("arg").serialize
    Thread.current[Tracing::KEY] = nil
    turn_on(rate: 0.0)
    job = TraceJob.deserialize(JSON.parse(JSON.generate(data)))
    Tracing.start_job(job)
    worker = Tracing.current
    assert worker
    assert_equal "req-16", worker.request_id
    assert_equal ctx.span_id, worker.parent_span_id
    Tracing.finish_job(job, name: "TraceJob", duration_ms: 3, error: false, error_class: nil, sampled: false)
    step = steps.first
    assert_equal "job", step["kind"]
    assert_equal ctx.span_id, step["parent_span_id"]

    forged = JSON.parse(JSON.generate(data))
    forged["upstate_trace"]["tracestate"] = "upstate=k1.#{"0" * 64}"
    job = TraceJob.deserialize(forged)
    Tracing.start_job(job)
    assert_nil Tracing.current
    Tracing.finish_job(job, name: "TraceJob", duration_ms: 3, error: false, error_class: nil, sampled: false)
    assert_nil Thread.current[Tracing::ORIGIN]
  end

  def test_job_macro_forces_every_run_including_subclasses
    turn_on(rate: 0.0)
    [ForcedJob, ForcedChild].each do |klass|
      job = klass.new
      Tracing.start_job(job)
      assert Tracing.current, klass.name
      assert_equal job.job_id, Tracing.current.request_id
      Tracing.finish_job(job, name: klass.name, duration_ms: 1, error: false, error_class: nil, sampled: false)
    end
    refute_empty steps
    job = TraceJob.new
    Tracing.start_job(job)
    assert_nil Tracing.current
    Tracing.finish_job(job, name: "TraceJob", duration_ms: 1, error: false, error_class: nil, sampled: false)
  end

  def test_a_job_run_inside_a_request_belongs_to_the_request
    Tracing.start_request(request_for({}, request_id: "req-7f3a9c1e"))
    job = TraceJob.new
    Tracing.start_job(job)
    Tracing.finish_job(job, name: "TraceJob", duration_ms: 1, error: false, error_class: nil, sampled: true)
    assert Thread.current[Tracing::ORIGIN], "the request is still being served"
  end

  # --- the reporter

  def reporter = Upstate::Rails::Reporter.instance

  def test_steps_ride_the_app_reports_batch_and_a_retry_keeps_its_batch_id
    ctx = Tracing::Context.new("req-16", :sampled, nil, Tracing.keys)
    Tracing.emit(ctx, :request, "PostsController#show", 12.0, false, nil)
    @responses = [Response.new(503, {}, nil)]
    reporter.flush
    assert_equal 1, @calls.size
    first = @calls.first
    assert_equal 1, first["trace"]["schema"]
    assert_equal "request", first["trace"]["steps"].first["kind"]
    assert_equal Upstate::Rails::VERSION, first["reporter"]["version"]
    assert first["batch_id"]
    reporter.instance_variable_set(:@retry_at, nil)
    reporter.flush
    assert_equal 2, @calls.size
    assert_equal first["batch_id"], @calls.last["batch_id"]
    assert_equal first["trace"], @calls.last["trace"]
  end

  def test_steps_dropped_from_a_waiting_batch_when_tracing_goes_off_keep_the_batch_id_for_the_rest
    ctx = Tracing::Context.new("req-16", :sampled, nil, Tracing.keys)
    Tracing.emit(ctx, :request, "PostsController#show", 12.0, false, nil)
    @responses = [Response.new(503, {}, nil)]
    reporter.flush
    Tracing.apply(nil)
    reporter.instance_variable_set(:@retry_at, nil)
    reporter.flush
    assert_equal 1, @calls.size, "a part that carried only steps is not sent once tracing is off"
  end

  def test_nothing_is_sent_without_steps
    reporter.flush
    assert_empty @calls
  end

  # --- review round

  def test_max_steps_of_one_holds_no_children_and_never_raises
    turn_on(max_steps: 1)
    FakeHTTP.new("a.example.com").tap { traced_context }.request(Net::HTTP::Get.new("/x"))
    ctx = Tracing.current
    ctx.sql_start
    ctx.sql_finish("SELECT 1", :postgres)
    Tracing.finish_request(name: "A#b", duration_ms: 1, error: false, error_class: nil, sampled: false)
    sent = steps
    assert_equal 1, sent.size
    assert_equal 2, sent.first["dropped"]
  end

  def test_failed_queries_are_errors_with_class_only_and_outrank_outbound_calls
    turn_on(max_steps: 2)
    ctx = traced_context
    ctx.http("GET a.example.com", 1.0, 1.0, "aaaaaaaaaaaaaaaa", nil)
    ctx.sql_start
    ctx.sql_finish("SELECT 1", :postgres, "ActiveRecord::StatementInvalid")
    Tracing.finish_request(name: "A#b", duration_ms: 1, error: false, error_class: nil, sampled: false)
    query = steps.find { |s| s["kind"] == "query" }
    assert query, "the failed query replaced the call"
    assert_equal true, query["error"]
    assert_equal "ActiveRecord::StatementInvalid", query["error_class"]
  end

  def test_job_error_keeps_the_trace_request_id_after_the_context_is_gone
    ctx = traced_context
    data = TraceJob.new.serialize
    Thread.current[Tracing::KEY] = nil
    job = TraceJob.deserialize(JSON.parse(JSON.generate(data)))
    Tracing.start_job(job)
    Tracing.finish_job(job, name: "TraceJob", duration_ms: 1, error: true, error_class: "RuntimeError", sampled: false)
    assert_nil Tracing.current
    assert_equal ctx.request_id, Upstate::Rails::Errors.job_context(job)["request_id"]
  end

  def test_forced_job_run_inline_upgrades_the_enclosing_request
    turn_on(rate: 0.0)
    Tracing.start_request(request_for({}, request_id: "req-7f3a9c1e"))
    assert_nil Tracing.current
    job = ForcedJob.new
    Tracing.start_job(job)
    assert Tracing.current, "perform_now of a forced job traces the request it runs in"
    assert_equal "req-7f3a9c1e", Tracing.current.request_id
  end

  def test_steps_from_before_tracing_went_off_are_never_sent
    ctx = Tracing::Context.new("req-16", :sampled, nil, Tracing.keys)
    Tracing.apply(nil)
    turn_on
    Tracing.emit(ctx, :request, "A#b", 1.0, false, nil)
    assert_empty steps, "an in-flight request that started before the disable is dropped"

    fresh = Tracing::Context.new("req-16", :sampled, nil, Tracing.keys)
    Tracing.emit(fresh, :request, "A#b", 1.0, false, nil)
    @responses = [Response.new(503, {}, nil)]
    reporter.flush
    Tracing.apply(nil)
    turn_on
    reporter.instance_variable_set(:@retry_at, nil)
    reporter.flush
    assert_equal 1, @calls.size, "a waiting batch of pre-disable steps is not resent"
  end

  def test_wire_request_id_survives_the_request_id_middleware
    seen = nil
    app = ActionDispatch::RequestId.new(->(env) { seen = env; [200, {}, []] }, header: "X-Request-Id")
    env = Rack::MockRequest.env_for("/posts", "HTTP_X_REQUEST_ID" => "svc.a:req-1")
    app.call(env)
    assert_equal "svcareq-1", seen["action_dispatch.request_id"], "Rails strips the dot and colon"
    assert_equal "svc.a:req-1", Tracing.request_id_of(seen)
    h = inbound("svc.a:req-1")
    turn_on(rate: 0.0)
    env = Rack::MockRequest.env_for("/posts", h.merge("HTTP_X_REQUEST_ID" => "svc.a:req-1"))
    ActionDispatch::RequestId.new(->(e) { env = e; [200, {}, []] }, header: "X-Request-Id").call(env)
    Tracing.start_request(ActionDispatch::Request.new(env))
    assert_equal "svc.a:req-1", Tracing.current&.request_id
    ctx = Upstate::Rails::Errors.request_context(env, RuntimeError.new("x"))
    assert_equal "svc.a:req-1", ctx["request_id"]
    assert_nil Tracing.request_id_of("HTTP_X_REQUEST_ID" => "bad id", "action_dispatch.request_id" => "badid")
    assert_equal "gen-1", Tracing.request_id_of("action_dispatch.request_id" => "gen-1")
  end

  def test_force_trace_inside_a_job_remembers_the_request_id_for_error_capture
    turn_on(rate: 0.0)
    job = TraceJob.new
    Tracing.start_job(job)
    assert Upstate::Rails.force_trace!
    Tracing.finish_job(job, name: "TraceJob", duration_ms: 1, error: true, error_class: "RuntimeError", sampled: false)
    assert_equal job.job_id, Upstate::Rails::Errors.job_context(job)["request_id"]
  end

  def test_stale_context_neither_propagates_nor_pushes
    ctx = traced_context
    Tracing.apply(nil)
    turn_on
    refute Tracing.live?(ctx)
    assert_nil Tracing.job_meta(ctx)
    Upstate::Rails.config.trace_propagate_hosts = ["internal.example.com"]
    req = Net::HTTP::Get.new("/x")
    FakeHTTP.new("internal.example.com").request(req)
    assert_nil req["traceparent"]
    gen = Tracing.generation
    Tracing.discard!
    Tracing.push([{"x" => 1}], gen)
    assert_empty steps
  end

  class RecordingBase
    attr_reader :seen

    def request(req, *)
      (@seen ||= []) << %w[x-request-id traceparent tracestate x-upstate-trace].to_h { |h| [h, req[h]] }
      Net::HTTPOK.new("1.1", "200", "OK")
    end
  end

  class RecordingHTTP < RecordingBase
    include Upstate::Rails::Tracing::NetHTTP
    def initialize(address) = @address = address
    attr_reader :address
  end

  def test_trace_headers_are_put_back_so_a_reused_request_never_leaks_them
    Upstate::Rails.config.trace_propagate_hosts = ["internal.example.com"]
    traced_context
    req = Net::HTTP::Get.new("/x")
    req["x-request-id"] = "caller-id"
    req["tracestate"] = "other=1"
    req["x-upstate-trace"] = "caller-token"
    inside = RecordingHTTP.new("internal.example.com")
    inside.request(req)
    assert_equal "req-16", inside.seen.last["x-request-id"]
    assert_match(/\Aupstate=k1\./, inside.seen.last["tracestate"])
    assert_nil inside.seen.last["x-upstate-trace"]
    assert_equal "caller-id", req["x-request-id"]
    assert_equal "other=1", req["tracestate"]
    assert_nil req["traceparent"]
    assert_equal "caller-token", req["x-upstate-trace"]
    outside = RecordingHTTP.new("api.stripe.com")
    outside.request(req)
    assert_equal "caller-id", outside.seen.last["x-request-id"]
    assert_equal "other=1", outside.seen.last["tracestate"]
    assert_nil outside.seen.last["traceparent"]
  end

  def test_a_forked_child_drops_inherited_steps_and_contexts
    ctx = Tracing::Context.new("req-16", :sampled, nil, Tracing.keys)
    Tracing.emit(ctx, :request, "A#b", 1.0, false, nil)
    assert Tracing.pending?
    Tracing.instance_variable_set(:@pid, Process.pid + 1) # as if inherited from a parent
    refute Tracing.pending?
    refute Tracing.live?(ctx)
    Tracing.emit(ctx, :request, "A#b", 1.0, false, nil)
    assert_empty steps
  end

  # --- continuing a stored context (queues and inbox tables)

  FIXTURE = {
    "request_id" => "req-suc305-fixture",
    "traceparent" => "00-6379ffceceea039076a62910aa39e816-00f067aa0ba902b7-01",
    "tracestate" => "upstate=k1.3e38ad9e3da8e162f376799ebd9dc4914b882e1b0167da5d76bb150141fda348"
  }.freeze

  def stored_from_request
    ctx = traced_context
    stored = JSON.parse(JSON.generate(Upstate::Rails.trace_context))
    Thread.current[Tracing::KEY] = nil
    turn_on(rate: 0.0)
    [ctx, stored]
  end

  def test_trace_context_is_empty_when_nothing_is_traced_and_holds_no_secret
    assert_equal({}, Upstate::Rails.trace_context)
    traced_context
    stored = Upstate::Rails.trace_context
    assert_equal %w[request_id traceparent tracestate], stored.keys.sort
    refute_includes JSON.generate(stored), SECRET
  end

  def test_continue_round_trip_joins_the_request_under_the_stored_span
    ctx, stored = stored_from_request
    result = Upstate::Rails.continue_trace(stored, name: "IngressDispatch") do
      assert_equal "req-16", Tracing.current_request_id
      :done
    end
    assert_equal :done, result
    step = steps.first
    assert_equal "job", step["kind"]
    assert_equal "IngressDispatch", step["name"]
    assert_equal "req-16", step["request_id"]
    assert_equal ctx.span_id, step["parent_span_id"]
    assert_nil Tracing.current
  end

  def test_continue_accepts_the_wrapper_and_symbol_keys
    ctx, stored = stored_from_request
    [{"upstate_trace" => stored}, {upstate_trace: stored.transform_keys(&:to_sym)}, stored.transform_keys(&:to_sym)].each do |form|
      Upstate::Rails.continue_trace(form, name: "W") { nil }
      assert_equal ctx.span_id, steps.first["parent_span_id"]
    end
  end

  def test_continue_records_queries_and_inherits_into_enqueued_jobs
    _, stored = stored_from_request
    meta = nil
    Upstate::Rails.continue_trace(stored, name: "Inbox") do
      ActiveRecord::Base.connection.execute("SELECT 1")
      meta = TraceJob.new.serialize["upstate_trace"]
    end
    assert_equal "req-16", meta["request_id"]
    all = steps
    root = all.find { |s| s["kind"] == "job" }
    assert_equal root["span_id"], all.find { |s| s["kind"] == "query" }["parent_span_id"]
    assert_match(/\A00-#{root["trace_id"]}-#{root["span_id"]}-01\z/, meta["traceparent"])
  end

  def test_continue_ignores_forged_garbage_and_empty_contexts
    _, stored = stored_from_request
    bad = [
      stored.merge("tracestate" => "upstate=k1.#{"0" * 64}"),
      stored.merge("request_id" => "req-other"),
      stored.merge("traceparent" => "garbage"),
      {"request_id" => 5}, "garbage", nil, 42, [], {}
    ]
    bad.each do |ctx|
      assert_equal :ran, Upstate::Rails.continue_trace(ctx, name: "X") { :ran }
    end
    assert_empty steps
  end

  def test_continue_does_nothing_when_tracing_is_off
    _, stored = stored_from_request
    Tracing.apply(nil)
    assert_equal 1, Upstate::Rails.continue_trace(stored, name: "X") { 1 }
    assert_empty steps
  end

  def test_continue_never_forces_a_trace_by_itself
    assert_nil Tracing.current
    Upstate::Rails.continue_trace({}, name: "X") { assert_nil Tracing.current }
    assert_nil Tracing.current
  end

  def test_continue_restores_the_outer_context_when_nested
    _, stored = stored_from_request
    outer = Tracing::Context.new("req-outer", :sampled, nil, Tracing.keys)
    Thread.current[Tracing::KEY] = outer
    Thread.current[Tracing::ORIGIN] = :outer_origin
    Upstate::Rails.continue_trace(stored, name: "Inner") do
      assert_equal "req-16", Tracing.current_request_id
    end
    assert_same outer, Tracing.current
    assert_equal :outer_origin, Thread.current[Tracing::ORIGIN]
  end

  def test_continue_propagates_exceptions_restores_context_and_marks_the_step
    _, stored = stored_from_request
    assert_raises(ArgumentError) do
      Upstate::Rails.continue_trace(stored, name: "Boom") { raise ArgumentError, "x" }
    end
    assert_nil Tracing.current
    assert_nil Thread.current[Tracing::ORIGIN]
    step = steps.first
    assert step["error"]
    assert_equal "ArgumentError", step["error_class"]
  end

  def test_cross_language_fixture_verifies_and_matches_our_output
    Tracing.apply({"rate" => 0.0, "kid" => "k1", "secret" => "0123456789abcdef0123456789abcdef"})
    keys = Tracing.keys
    assert_equal [:inherited, "00f067aa0ba902b7"],
      Tracing.decide(FIXTURE["request_id"], traceparent: FIXTURE["traceparent"], tracestate: FIXTURE["tracestate"], keys: keys)
    assert_equal FIXTURE["traceparent"], "00-#{Tracing.trace_id(FIXTURE["request_id"])}-00f067aa0ba902b7-01"
    assert_equal FIXTURE["tracestate"], "upstate=k1.#{Tracing.signature(keys.secret, FIXTURE["request_id"])}"
    Upstate::Rails.continue_trace(FIXTURE, name: "Fixture") { nil }
    assert_equal "00f067aa0ba902b7", steps.first["parent_span_id"]
  end

  def test_concurrent_key_changes_never_leave_keys_without_subscribers
    block = {"rate" => 1, "kid" => "k1", "secret" => SECRET}
    20.times do
      threads = [Thread.new { Tracing.apply(block) }, Thread.new { Tracing.apply(nil) }]
      threads.each(&:join)
      Tracing.apply(block)
      assert Upstate::Rails.instance_variable_get(:@trace_subscribers), "keys are held, so the subscribers are attached"
    end
  end
end
