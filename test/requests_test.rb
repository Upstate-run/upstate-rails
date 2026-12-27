# frozen_string_literal: true

require "test_helper"
require "zlib"
require "stringio"

class RequestsTest < Minitest::Test
  MINUTE = 1_800_000_000

  class PostsController < ActionController::Base
    def show = head(:ok)

    def boom = raise("secret-message")

    def missing = raise(ActiveRecord::RecordNotFound)

    def bad = head(:service_unavailable)

    def stream = self.response_body = Enumerator.new { |y| y << "a" << "b" }
  end

  class Engine < ::Rails::Engine
    isolate_namespace RequestsTest
  end

  class Inner < ::Rails::Engine
    isolate_namespace RequestsTest
  end

  ROUTES = proc do
    get "/posts/:id", to: "requests_test/posts#show"
    get "/boom/:id", to: "requests_test/posts#boom"
    get "/missing/:id", to: "requests_test/posts#missing"
    get "/bad", to: "requests_test/posts#bad"
    get "/stream", to: "requests_test/posts#stream"
    get "/pass/:id", to: ->(_) { [404, {"x-cascade" => "pass"}, []] }
    get "/up", to: ->(_) { [200, {}, []] }
    get "/socket", to: ->(_) { [-1, {}, []] }
    scope "(:locale)", locale: /en|de/ do
      get "/pages/:slug", to: ->(_) { [200, {}, []] }
    end
    mount Engine, at: "/blog", as: :blog
    mount Engine, at: "/orgs/:org_id/blog", as: :org_blog
    mount ->(_) { [200, {}, []] }, at: "/rack"
  end

  def setup
    @token = ENV["UPSTATE_HEALTH_TOKEN"]
    ENV["UPSTATE_HEALTH_TOKEN"] = "tok_test_value"
    @now = MINUTE
    @answer = {"errors" => "counts", "requests" => true}
    @status = 200
    settings = Upstate::Rails::Settings.new(thread: false, fetcher: -> { [@status, @answer] })
    Upstate::Rails::Settings.instance_variable_set(:@instance, settings)
    @requests = Upstate::Rails::Requests.new(clock: -> { @now })
    Upstate::Rails::Requests.instance_variable_set(:@instance, @requests)
    @calls = []
    @responses = []
    sender = lambda do |gz|
      @calls << JSON.parse(Zlib::GzipReader.new(StringIO.new(gz)).read)
      [@responses.shift || 202, {}, nil]
    end
    @reporter = Upstate::Rails::Reporter.new(sender: sender, clock: -> { Time.at(@now) }, thread: false)
    Upstate::Rails::Reporter.instance_variable_set(:@instance, @reporter)
    settings.check!

    Engine.routes.draw do
      get "/", to: "posts#show"
      get "/entries/:id", to: "posts#show"
      mount Inner, at: "/inner"
    end
    Inner.routes.draw { get "/deep/:id", to: "posts#show" }
    DummyApp.routes.draw(&ROUTES)
  end

  def teardown
    ENV["UPSTATE_HEALTH_TOKEN"] = @token
    Upstate::Rails.config.requests = nil
    Upstate::Rails::Reporter.reset!
    Upstate::Rails::Requests.reset!
    DummyApp.routes.draw {}
  end

  def get(path, method: "GET")
    Rack::MockRequest.new(DummyApp).request(method, path)
  end

  def minutes
    @now += 60
    @requests.section&.fetch(:section)&.fetch("minutes") || []
  ensure
    @now -= 60
  end

  def routes = minutes.flat_map { |m| m["routes"] }.to_h { |r| [r["route"], r["count"]] }

  def report
    @now += 60
    @reporter.flush
    @calls.last
  end

  def test_a_request_is_counted_by_its_pattern_and_the_raw_path_never_leaves
    assert_equal 200, get("/posts/8675309?token=hunter2").status
    body = report
    assert_equal 1, body.dig("requests", "schema")
    minute = body.dig("requests", "minutes").first
    assert_equal Time.at(MINUTE).utc.strftime("%Y-%m-%dT%H:%M:00Z"), minute["minute"]
    assert_equal 1, minute["count"]
    assert_equal 0, minute["errors"]
    assert_equal 12, minute["duration_buckets"].size
    assert_equal ["GET /posts/:id"], minute["routes"].map { |r| r["route"] }
    refute_match(/8675309|hunter2/, JSON.generate(body))
    assert body["batch_id"]
  end

  def test_raised_and_5xx_are_errors_and_a_404_is_not
    assert_equal 500, get("/boom/1").status
    assert_equal 503, get("/bad").status
    assert_equal 404, get("/missing/1").status
    assert_equal 404, get("/nothing/here").status
    minute = minutes.first
    assert_equal 4, minute["count"]
    assert_equal 2, minute["errors"]
    assert_equal({"GET /boom/:id" => 1, "GET /bad" => 1, "GET /missing/:id" => 1}, routes)
  end

  def test_the_middleware_reraises_what_the_app_raised_and_times_it
    error = RuntimeError.new("x")
    middleware = Upstate::Rails::Errors::Middleware.new(->(_) { raise error })
    raised = assert_raises(RuntimeError) { middleware.call(Rack::MockRequest.env_for("/a")) }
    assert_same error, raised
    assert_equal [1, 1], minutes.first.values_at("count", "errors")
    assert_equal 1, minutes.first["duration_buckets"].sum
  end

  def test_a_streamed_body_is_passed_on_untouched_and_a_hijack_is_not_counted
    body = Enumerator.new { |y| y << "a" }
    response = [200, {}, body]
    assert_same response, Upstate::Rails::Errors::Middleware.new(->(_) { response }).call(Rack::MockRequest.env_for("/s"))
    assert_equal "ab", get("/stream").body
    get("/socket")
    assert_equal 2, minutes.first["count"]
  end

  def test_engines_rack_mounts_and_optional_scopes_resolve_to_patterns
    %w[/blog /blog/entries/7 /blog/inner/deep/9 /orgs/4242/blog/entries/7 /rack/anything/55 /de/pages/hello /pages/hello].each { |p| get(p) }
    assert_equal(
      {"GET /blog" => 1, "GET /blog/entries/:id" => 1, "GET /blog/inner/deep/:id" => 1,
       "GET /orgs/:org_id/blog/entries/:id" => 1, "GET /rack" => 1, "GET /(:locale)/pages/:slug" => 2},
      routes
    )
    refute_match(/4242|55|hello/, JSON.generate(minutes))
  end

  def test_a_route_that_passed_is_not_named
    get("/pass/1")
    assert_equal 1, minutes.first["count"]
    assert_equal({}, routes)
  end

  def test_health_paths_are_not_counted
    %w[/up /up/ /health /healthz /healthcheck /ready /readyz /livez /ping /upstate/health /health/db /up/x /UP].each { |p| get(p) }
    assert_equal [], minutes
    get("/upfront")
    get("/healthy")
    assert_equal 2, minutes.first["count"]
  end

  def test_bucket_edges_are_inclusive
    bounds = [5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10_000]
    bounds.each_with_index do |ms, i|
      @requests.clear
      @requests.record("GET", "/a", ms.to_f, false)
      assert_equal i, minutes.first["duration_buckets"].index(1), "#{ms} ms"
      @requests.clear
      @requests.record("GET", "/a", ms + 0.001, false)
      assert_equal i + 1, minutes.first["duration_buckets"].index(1), "over #{ms} ms"
    end
  end

  def test_each_closed_minute_is_sent_once_and_the_running_one_waits
    get("/posts/1")
    @reporter.flush
    assert_empty @calls
    @now += 60
    get("/posts/2")
    assert_equal 1, @reporter.flush + @calls.size
    assert_equal [1], @calls.last.dig("requests", "minutes").map { |m| m["count"] }
    @reporter.flush
    assert_equal 1, @calls.size
    report
    assert_equal 2, @calls.size
    assert_equal Time.at(MINUTE + 60).utc.strftime("%Y-%m-%dT%H:%M:00Z"), @calls.last.dig("requests", "minutes", 0, "minute")
    assert_equal 1, @calls.last.dig("requests", "minutes").size
  end

  def test_a_retry_resends_the_same_body_and_batch_id
    get("/posts/1")
    @responses = [503]
    report
    get("/posts/2")
    @now += 60
    @reporter.flush(deadline: @now + 5)
    assert_equal @calls[0], @calls[1]
    assert_equal 3, @calls.size # then the minute that closed meanwhile
    refute_equal @calls[1]["batch_id"], @calls[2]["batch_id"]
  end

  def test_nothing_is_counted_unless_upstate_asks
    [{"errors" => "counts"}, {"errors" => "off", "requests" => true}, {"errors" => "counts", "requests" => "true"}].each do |answer|
      @answer = answer
      Upstate::Rails::Settings.instance.check!
      get("/posts/1")
      assert_equal 0, @requests.held_minutes, answer.inspect
    end
  end

  def test_an_answer_that_stops_asking_drops_what_was_collected_and_a_failed_check_keeps_it
    get("/posts/1")
    @status = 503
    Upstate::Rails::Settings.instance.check!
    assert_equal 1, @requests.held_minutes
    @status = 404
    Upstate::Rails::Settings.instance.check!
    assert_equal 0, @requests.held_minutes
    refute Upstate::Rails::Settings.instance.requests?
  end

  def test_a_batch_waiting_for_a_retry_loses_its_numbers_when_upstate_stops_asking
    get("/posts/1")
    @responses = [503]
    report
    @answer = {"errors" => "counts"}
    Upstate::Rails::Settings.instance.check!
    @reporter.flush(deadline: @now + 5)
    assert_equal 1, @calls.size
    assert_equal 0, @reporter.queue_size
  end

  def test_opting_out
    Upstate::Rails.config.requests = false
    get("/posts/1")
    Upstate::Rails.config.requests = nil
    %w[0 false].each do |value|
      with_env("UPSTATE_REQUESTS" => value) { get("/posts/1") }
    end
    with_env("UPSTATE_ERRORS" => "0") { get("/posts/1") }
    assert_equal 0, @requests.held_minutes
    with_env("UPSTATE_REQUESTS" => "1") { get("/posts/1") }
    assert_equal 1, @requests.held_minutes
  end

  def test_routes_are_bounded_and_the_busiest_thirty_are_sent
    500.times { |i| @requests.record("GET", "/r#{i}/:id", 1.0, false) }
    3.times { @requests.record("GET", "/r199/:id", 1.0, true) }
    minute = minutes.first
    assert_equal 503, minute["count"]
    assert_equal 30, minute["routes"].size
    assert_equal ["GET /r199/:id", 4, 3], minute["routes"].first.values_at("route", "count", "errors")
  end

  def test_minutes_are_bounded_and_the_oldest_dropped
    40.times do
      @requests.record("GET", "/a", 1.0, false)
      @now += 60
    end
    assert_equal 20, @requests.held_minutes
    assert_equal 15, @requests.section[:section]["minutes"].size
  end

  def test_anything_that_is_not_a_pattern_counts_in_the_total_only
    @requests.record("GET", "/bad path?x=1", 1.0, false)
    @requests.record("PROPFIND", "/a", 1.0, false)
    @requests.record("GET", "/#{"a" * 200}", 1.0, false)
    @requests.record("GET", nil, 1.0, false)
    assert_equal 4, minutes.first["count"]
    assert_equal({}, routes)
  end

  def test_concurrent_threads_lose_nothing
    8.times.map { Thread.new { 500.times { |i| @requests.record("GET", "/a", 7.0, i % 100 == 0) } } }.each(&:join)
    assert_equal [4000, 40], minutes.first.values_at("count", "errors")
  end

  def test_a_forked_worker_starts_empty
    skip "no fork" unless Process.respond_to?(:fork)

    get("/posts/1")
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      get("/bad")
      writer.write(JSON.generate(minutes.map { |m| m.values_at("count", "errors") }))
      writer.close
      exit!(0)
    end
    writer.close
    assert_equal [[1, 1]], JSON.parse(reader.read)
    Process.wait(pid)
    assert_equal [1, 0], minutes.first.values_at("count", "errors")
  end

  def test_a_counting_failure_never_reaches_the_app
    @requests.define_singleton_method(:record) { |*| raise "broken" }
    assert_equal 200, get("/posts/1").status
    assert_equal 500, get("/boom/1").status
  end

  def test_the_exit_flush_sends_closed_minutes
    get("/posts/1")
    @now += 60
    @reporter.flush_at_exit
    assert_equal 1, @calls.size
  end

  # A reporter whose next request is cut off by its thread being killed, as a dying thread is.
  def interrupt_next_send
    sender = @reporter.instance_variable_get(:@sender)
    @reporter.instance_variable_set(:@sender, lambda do |gz|
      @calls << JSON.parse(Zlib::GzipReader.new(StringIO.new(gz)).read)
      @reporter.instance_variable_set(:@sender, sender)
      Thread.current.kill
    end)
    @now += 60
    Thread.new { @reporter.flush }.join
  end

  def test_a_thread_that_dies_while_sending_leaves_the_numbers_to_go_again_under_the_same_batch_id
    get("/posts/1")
    interrupt_next_send
    get("/bad")
    @now += 60
    @reporter.flush
    first, again, newer = @calls
    assert_equal 3, @calls.size
    assert_equal first.values_at("batch_id", "requests"), again.values_at("batch_id", "requests")
    refute_equal again["batch_id"], newer["batch_id"]
    assert_equal ["GET /bad"], newer.dig("requests", "minutes").flat_map { |m| m["routes"] }.map { |r| r["route"] }
    @reporter.flush
    assert_equal 3, @calls.size
  end

  def test_a_thread_that_dies_during_a_retry_keeps_the_batch_id
    get("/posts/1")
    @responses = [503]
    report
    @now += 540 # past the backoff, the minute still inside what is kept
    interrupt_next_send
    @reporter.flush(deadline: @now + 5)
    assert_equal 1, @calls.map { |c| c.values_at("batch_id", "requests") }.uniq.size
    assert_equal 3, @calls.size
  end

  def test_an_interrupted_send_is_given_up_when_upstate_stops_asking
    get("/posts/1")
    interrupt_next_send
    @answer = {"errors" => "counts"}
    Upstate::Rails::Settings.instance.check!
    @reporter.flush
    assert_equal 1, @calls.size
    assert_nil @requests.claimed
  end

  def test_a_forked_worker_does_not_send_the_parents_pending_batch
    skip "no fork" unless Process.respond_to?(:fork)

    get("/posts/1")
    @responses = [503]
    report
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      @calls.clear
      @reporter.flush(deadline: @now + 5)
      inherited = @calls.size
      get("/bad")
      @now += 60
      @reporter.flush(deadline: @now + 5)
      writer.write(JSON.generate([inherited, @requests.claimed, @calls]))
      writer.close
      exit!(0)
    end
    writer.close
    inherited, claim, sent = JSON.parse(reader.read)
    Process.wait(pid)
    assert_equal 0, inherited
    assert_nil claim
    assert_equal 1, sent.size
    refute_equal @calls[0]["batch_id"], sent[0]["batch_id"]
    assert_equal ["GET /bad"], sent[0].dig("requests", "minutes").flat_map { |m| m["routes"] }.map { |r| r["route"] }
    @reporter.flush(deadline: @now + 5)
    assert_equal @calls[0], @calls[1]
  end

  def stop_asking_and_ask_again
    @answer = {"errors" => "counts"}
    Upstate::Rails::Settings.instance.check!
    @answer = {"errors" => "counts", "requests" => true}
    Upstate::Rails::Settings.instance.check!
  end

  def test_the_exit_flush_sends_an_interrupted_batch_older_than_the_section_window
    get("/posts/1")
    interrupt_next_send
    @now += 20 * 60
    assert_nil @requests.section
    @reporter.flush_at_exit
    assert_equal 2, @calls.size
    assert_equal @calls[0].values_at("batch_id", "requests"), @calls[1].values_at("batch_id", "requests")
  end

  def test_a_batch_dropped_while_waiting_for_a_retry_stays_dropped_when_asked_again
    get("/posts/1")
    @responses = [503]
    report
    stop_asking_and_ask_again
    @reporter.flush(deadline: @now + 5)
    assert_equal 1, @calls.size
    assert_equal 0, @reporter.queue_size
  end

  def test_a_request_running_while_collection_stops_is_not_recorded
    stops = [
      -> {
        @answer = {"errors" => "counts"}
        Upstate::Rails::Settings.instance.check!
      },
      -> { stop_asking_and_ask_again }
    ]
    stops.each do |stop|
      app = ->(_) {
        stop.call
        [200, {}, []]
      }
      Upstate::Rails::Errors::Middleware.new(app).call(Rack::MockRequest.env_for("/a"))
      assert_equal 0, @requests.held_minutes
      @answer = {"errors" => "counts", "requests" => true}
      Upstate::Rails::Settings.instance.check!
    end
  end

  def test_a_path_that_more_than_one_mount_matches_counts_in_the_total_only
    DummyApp.routes.draw do
      constraints(->(_) { false }) { mount Engine, at: "/:tenant", as: :tenant }
      mount Engine, at: "/blog", as: :blog
    end
    assert_equal 200, get("/blog/entries/1").status
    assert_equal 1, minutes.first["count"]
    assert_equal({}, routes)
  end

  def test_an_engine_route_named_like_its_mount_is_not_mistaken_for_the_mount
    Engine.routes.draw { get "/blog", to: "posts#show" }
    assert_equal 200, get("/blog/blog").status
    assert_equal 1, minutes.first["count"]
    assert_equal({}, routes)
  end

  def test_a_path_that_an_engine_at_the_root_does_not_route_is_not_named
    DummyApp.routes.draw { mount Engine, at: "/" }
    assert_equal 404, get("/wp-login.php").status
    assert_equal({}, routes)
    get("/")
    get("/entries/1")
    assert_equal({"GET /" => 1, "GET /entries/:id" => 1}, routes)
    assert_equal 3, minutes.first["count"]
  end
end
