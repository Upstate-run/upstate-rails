# frozen_string_literal: true

require "test_helper"
require "zlib"
require "stringio"
require "socket"

class PerformanceTest < Minitest::Test
  Perf = Upstate::Rails::Performance
  Response = Struct.new(:status, :headers, :body)
  T0 = Time.at(1_800_000_040) # 40 s into a minute

  def setup
    @dir = Dir.mktmpdir("upstate-perf")
    @now = T0
    @calls = []
    @responses = []
    @saved = [ENV["UPSTATE_HEALTH_TOKEN"], Upstate::Rails.config.instance_variable_get(:@errors), Upstate::Rails.config.role]
    ENV["UPSTATE_HEALTH_TOKEN"] = "tok_test_value"
    Upstate::Rails.config.errors = nil
    Upstate::Rails.config.role = "web"
    Upstate::Rails.rollup = Upstate::Rails::ActionRollup.new(clock: -> { @now }, dir: @dir)
    Upstate::Rails.job_rollup = Upstate::Rails::ActionRollup.new(clock: -> { @now }, dir: @dir, kind: :jobs)
    Perf.instance_variable_set(:@instance, Perf.new(clock: -> { @now }).tap { |p| p.instance_variable_set(:@booted_at, T0.to_f - 3600) })
    sender = lambda do |gz|
      @calls << JSON.parse(Zlib::GzipReader.new(StringIO.new(gz)).read)
      r = @responses.shift || Response.new(202, {}, nil)
      [r.status, r.headers, r.body]
    end
    @reporter = Upstate::Rails::Reporter.new(sender: sender, clock: -> { @now }, thread: false)
    Upstate::Rails::Reporter.instance_variable_set(:@instance, @reporter)
    sampling(:above_p95)
  end

  def teardown
    ENV["UPSTATE_HEALTH_TOKEN"], errors, role = @saved
    Upstate::Rails.config.errors = errors
    Upstate::Rails.config.role = role
    Upstate::Rails.unsubscribe!
    Upstate::Rails.rollup = nil
    Upstate::Rails.job_rollup = nil
    Perf.reset!
    Upstate::Rails::Reporter.reset!
    FileUtils.remove_entry(@dir)
  end

  def sampling(level)
    s = Upstate::Rails::Settings.instance
    s.instance_variable_set(:@sampling, level)
    (level == :off) ? Upstate::Rails.detach_performance! : Upstate::Rails.attach_performance!
  end

  def perf = Perf.instance

  # A monotonic time `offset` seconds after the trace began (events carry monotonic times).
  def mono(trace, offset) = trace.instance_variable_get(:@origin) + offset

  # A trace with `n` queries (statement text from the block) and a finish at `duration_ms`.
  def run_request(name: "PostsController#show", duration_ms: 50, queries: [], status: 200, view_ms: 4.0, db_ms: nil, &extra)
    trace = Perf.start_trace(:request)
    queries.each_with_index do |(sql, binds), i|
      trace&.sql(sql, binds, mono(trace, i * 0.001), 0.5)
    end
    extra&.call(trace)
    return nil unless trace

    Perf.take_trace
    db, view, http = perf.finish(trace, name: name, duration_ms: duration_ms, status: status, view_ms: view_ms, db_ms: db_ms)
    Upstate::Rails.rollup.record(name, duration_ms, db, false, view_ms: view, http_ms: http)
  end

  def bind(value) = [Struct.new(:value_before_type_cast) { def hash = value_before_type_cast.hash }.new(value)]

  def samples = perf.payload(nil).then { |r| r ? r[:section]["samples"] : [] }

  def close_minute = @now += 60

  # --- off by default -------------------------------------------------------------------------

  def test_nothing_is_traced_while_sampling_is_off
    sampling(:off)
    assert_nil Perf.start_trace(:request)
    assert_nil run_request
    close_minute
    assert_nil perf.payload(nil)
    refute Perf.enabled?
  end

  def test_nothing_is_traced_without_a_health_token
    ENV["UPSTATE_HEALTH_TOKEN"] = ""
    assert_nil Perf.start_trace(:request)
  end

  def test_nothing_is_traced_when_the_app_turns_the_reporter_off
    Upstate::Rails.config.errors = false
    assert_nil Perf.start_trace(:request)
  end

  # --- end to end through the notifications ---------------------------------------------------

  def test_subscribers_fill_the_breakdown_and_one_sample
    Upstate::Rails.subscribe!
    ActiveSupport::Notifications.subscribe("probe.test") { |*| } # keep the registry warm
    sampling(:all)
    n = ActiveSupport::Notifications
    n.instrument("start_processing.action_controller", controller: "PostsController", action: "show")
    n.instrument("sql.active_record", sql: "SELECT * FROM posts WHERE id = $1", binds: bind(7), name: "Post Load") { sleep 0.004 }
    n.instrument("sql.active_record", sql: "SELECT 1", name: "SCHEMA") {}
    n.instrument("sql.active_record", sql: "SELECT 2", cached: true, name: "CACHE") {}
    n.instrument("render_template.action_view", identifier: "#{::Rails.root}/app/views/posts/show.html.erb") { sleep 0.01 }
    n.instrument("process_action.action_controller", controller: "PostsController", action: "show", status: 200,
      db_runtime: 4.0, view_runtime: 10.0) {}
    close_minute
    item = perf.payload(nil)[:section]["endpoints"].first
    assert_equal "PostsController#show", item["name"]
    assert_equal 1, item["count"]
    assert_in_delta 4.0, item["db_ms"], 0.01
    assert_in_delta 10.0, item["view_ms"], 0.01
    sample = perf.payload(nil)[:section]["samples"].first
    assert_equal %w[render sql], sample["spans"].map { |s| s["kind"] }.sort
    refute(sample["spans"].any? { |s| s["name"].include?("SELECT 1") || s["name"].include?("SELECT 2") })
    assert_equal "posts/show.html.erb", sample["spans"].find { |s| s["kind"] == "render" }["name"]
    assert_equal 2, sample["spans_total"]
    assert_equal false, sample["deploy_window"]
    assert_nil Perf.current_trace
  end

  def test_a_sample_carries_the_request_id_when_it_is_usable
    sampling(:all)
    trace = Perf.start_trace(:request)
    Perf.take_trace
    perf.finish(trace, name: "PostsController#show", duration_ms: 50, status: 200, request_id: "req-1.a:b")
    trace = Perf.start_trace(:request)
    Perf.take_trace
    perf.finish(trace, name: "PostsController#new", duration_ms: 50, status: 200, request_id: "bad id!")
    trace = Perf.start_trace(:request)
    Perf.take_trace
    perf.finish(trace, name: "PostsController#edit", duration_ms: 50, status: 200)
    close_minute
    by_name = samples.to_h { |sample| [sample["name"], sample] }
    assert_equal "req-1.a:b", by_name["PostsController#show"]["request_id"]
    refute by_name["PostsController#new"].key?("request_id")
    refute by_name["PostsController#edit"].key?("request_id")
  end

  def test_the_request_subscriber_sends_the_request_id_of_the_request_being_served
    Upstate::Rails.subscribe!
    sampling(:all)
    request = Struct.new(:env).new({"HTTP_X_REQUEST_ID" => "req-served-1"})
    n = ActiveSupport::Notifications
    n.instrument("start_processing.action_controller", controller: "PostsController", action: "show")
    n.instrument("process_action.action_controller", controller: "PostsController", action: "show", status: 200,
      db_runtime: 4.0, view_runtime: 10.0, request: request) {}
    close_minute
    assert_equal "req-served-1", samples.first["request_id"]
  end

  def test_an_inline_job_sample_uses_the_enclosing_request_id_not_the_job_id
    Upstate::Rails.subscribe!
    sampling(:all)
    Object.const_set(:ReportJob, Class.new(ActiveJob::Base)) unless defined?(::ReportJob)
    request = Struct.new(:env).new({"HTTP_X_REQUEST_ID" => "req-outer-1"})
    Thread.current[Upstate::Rails::Tracing::ORIGIN] = request
    job = ::ReportJob.new
    n = ActiveSupport::Notifications
    n.instrument("perform_start.active_job", job: job)
    n.instrument("perform.active_job", job: job) { sleep 0.002 }
    close_minute
    assert_equal "req-outer-1", samples.find { |s| s["kind"] == "job" }["request_id"]
  ensure
    Thread.current[Upstate::Rails::Tracing::ORIGIN] = nil
  end

  def test_a_job_sample_prefers_the_active_trace_context_over_inherited_metadata
    Upstate::Rails.subscribe!
    sampling(:all)
    job = Struct.new(:job_id).new("job-7")
    job.instance_variable_set(:@upstate_trace_meta, {"request_id" => "inherited-1"})
    ctx = Struct.new(:request_id).new("job-7")
    Thread.current[Upstate::Rails::Tracing::KEY] = ctx
    assert_equal "job-7", Upstate::Rails::Tracing.current_origin_request_id(job)
    Thread.current[Upstate::Rails::Tracing::KEY] = nil
    assert_equal "inherited-1", Upstate::Rails::Tracing.current_origin_request_id(job)
  ensure
    Thread.current[Upstate::Rails::Tracing::KEY] = nil
  end

  def test_jobs_get_a_breakdown_and_sample_from_perform_events
    Upstate::Rails.subscribe!
    sampling(:all)
    job_class = Class.new(ActiveJob::Base)
    Object.const_set(:ReportJob, job_class) unless defined?(::ReportJob)
    n = ActiveSupport::Notifications
    job = ::ReportJob.new
    n.instrument("perform_start.active_job", job: job)
    n.instrument("sql.active_record", sql: "SELECT 1 FROM reports", name: "Report Load") { sleep 0.02 }
    n.instrument("perform.active_job", job: job) {}
    close_minute
    section = perf.payload(nil)[:section]
    job_item = section["jobs"].first
    assert_equal "ReportJob", job_item["name"]
    assert_operator job_item["db_ms"], :>=, 19.0
    assert_equal "job", section["samples"].first["kind"]
  end

  def test_a_request_without_a_trace_still_counts_as_before
    Upstate::Rails.subscribe!
    sampling(:off)
    ActiveSupport::Notifications.instrument("process_action.action_controller",
      controller: "PostsController", action: "show", status: 200, db_runtime: 3.0, view_runtime: 9.0) {}
    close_minute
    e = Upstate::Rails.rollup.snapshot_closed.values.first.fetch("PostsController#show")
    assert_equal 1, e["count"]
    assert_equal 3.0, e["db_ms"]
    assert_equal 0.0, e["view_ms"]
  end

  def test_outbound_http_is_timed_by_host_only
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    Thread.new do
      client = server.accept
      while (line = client.gets) && line != "\r\n"; end
      client.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      client.close
    end
    Perf.install_http!
    sampling(:all)
    trace = Perf.start_trace(:request)
    secret_path = "/hook/" + ("t0k" * 6)
    Net::HTTP.get_response(URI("http://127.0.0.1:#{port}#{secret_path}?q=1"))
    Perf.take_trace
    assert_operator trace.http_ms, :>, 0
    assert_equal [[:http, "GET [ip]"]], trace.spans.map { |s| s[0, 2] }
    perf.finish(trace, name: "HooksController#show", duration_ms: 20, status: 200)
    close_minute
    refute_includes JSON.generate(perf.payload(nil)[:section]), secret_path
  ensure
    server&.close
  end

  # --- SQL normalisation and secrets ----------------------------------------------------------

  def test_normalized_sql_has_no_literals_or_binds
    token = "sk_" + "live_" + ("a1" * 12)
    email = "pat" + "@" + "example.test"
    sql = "/* controller:posts */ SELECT * FROM users WHERE email = '#{email}' AND api_token = '#{token}' " \
          "AND id IN (1, 2, 3) AND age > 41.5 AND n = $1 -- trailing 99"
    out = Perf.normalize_sql(sql)
    refute_includes out, email
    refute_includes out, token
    refute_includes out, "controller"
    refute_includes out, "trailing"
    assert_equal "SELECT * FROM users WHERE email = ? AND api_token = ? AND id IN (?) AND age > ? AND n = ?", out
  end

  def test_sample_sql_never_carries_values
    sampling(:all)
    token = "sk_" + "live_" + ("b2" * 12)
    run_request(duration_ms: 80, queries: [["SELECT * FROM keys WHERE token = '#{token}' AND password = 'hunter2'", []]])
    close_minute
    json = JSON.generate(perf.payload(nil)[:section])
    refute_includes json, token
    refute_includes json, "hunter2"
    assert_includes json, "keys"
  end

  # --- N+1 hints ------------------------------------------------------------------------------

  def test_n_plus_one_hint_carries_a_fingerprint_and_counts_only
    sampling(:above_p95)
    secrets = Array.new(6) { |i| "val" + ("x" * 8) + i.to_s }
    queries = secrets.map { |v| ["SELECT * FROM comments WHERE post_id = $1", bind(v)] }
    run_request(queries: queries)
    close_minute
    section = perf.payload(nil)[:section]
    hint = section["n_plus_one"].first
    assert_equal "PostsController#show", hint["endpoint"]
    assert_equal 6, hint["repeats"]
    assert_equal 6, hint["distinct_binds"]
    assert_match(/\A[0-9a-f]{16}\z/, hint["fingerprint"])
    assert_equal %w[distinct_binds endpoint fingerprint kind minute query repeats total_ms], hint.keys.sort
    assert_equal "SELECT * FROM comments WHERE post_id = ?", hint["query"]
    assert_kind_of Integer, hint["total_ms"]
    assert_equal Perf.fingerprint("SELECT * FROM comments WHERE post_id = $1"), hint["fingerprint"]
    secrets.each { |v| refute_includes JSON.generate(section), v }
  end

  # Where a repeated statement runs.
  Location = Struct.new(:absolute_path, :path, :lineno)

  def test_call_site_is_the_first_app_frame_relative_to_the_root
    root = Rails.root.to_s
    frames = [
      Location.new("/gems/activerecord/lib/x.rb", "x.rb", 5),
      Location.new("#{root}/vendor/bundle/ruby/3.3/gems/foo/lib/foo.rb", "foo.rb", 9),
      Location.new("#{root}/app/models/post.rb", "app/models/post.rb", 12),
      Location.new("#{root}/app/controllers/posts_controller.rb", "x", 3)
    ]
    assert_equal "app/models/post.rb:12", Perf.call_site(frames)
    assert_nil Perf.call_site([frames[0], frames[1]])
    assert_nil Perf.call_site([])
  end

  def test_n_plus_one_hint_carries_the_call_site_of_the_second_run
    sampling(:above_p95)
    path = File.join(Rails.root.to_s, "app/models/post.rb")
    queries = Array.new(6) { |i| ["SELECT * FROM comments WHERE post_id = $1", bind(i)] }
    run_request do |trace|
      queries.each_with_index do |(sql, binds), i|
        eval("trace.sql(sql, binds, mono(trace, i * 0.001), 0.5)", binding, path, 12 + i) # standard:disable Security/Eval
      end
    end
    close_minute
    hint = perf.payload(nil)[:section]["n_plus_one"].first
    assert_equal "app/models/post.rb:13", hint["call_site"]
    refute_includes hint["call_site"], Rails.root.to_s
  end

  def test_call_site_is_found_for_statements_that_repeat_only_after_normalisation
    sampling(:above_p95)
    path = File.join(Rails.root.to_s, "app/models/post.rb")
    run_request do |trace|
      (1..6).each do |n|
        marks = (1..n).map { |i| "$#{i}" }.join(", ")
        sql = "SELECT * FROM comments WHERE post_id IN (#{marks})"
        binds = bind(n)
        eval("trace.sql(sql, binds, mono(trace, n * 0.001), 0.5)", binding, path, 20 + n) # standard:disable Security/Eval
      end
    end
    close_minute
    hint = perf.payload(nil)[:section]["n_plus_one"].first
    assert_equal "app/models/post.rb:22", hint["call_site"]
  end

  def test_inline_literals_are_grouped_by_normalised_text
    queries = (1..6).map { |i| ["SELECT * FROM comments WHERE post_id = #{i}", []] }
    run_request(queries: queries)
    close_minute
    hint = perf.payload(nil)[:section]["n_plus_one"].first
    assert_equal 6, hint["repeats"]
    assert_equal 6, hint["distinct_binds"]
  end

  def test_the_same_binds_repeated_are_not_a_hint
    run_request(queries: Array.new(8) { ["SELECT * FROM comments WHERE post_id = $1", bind(1)] })
    close_minute
    assert_empty perf.payload(nil)[:section]["n_plus_one"]
  end

  def test_at_most_three_hints_per_request
    queries = (1..5).flat_map { |t| (1..6).map { |i| ["SELECT * FROM t#{t} WHERE id = $1", bind(i)] } }
    run_request(queries: queries)
    close_minute
    assert_equal 3, perf.payload(nil)[:section]["n_plus_one"].size
  end

  # --- spans ----------------------------------------------------------------------------------

  def test_a_sample_keeps_the_eight_longest_spans_and_counts_the_rest
    sampling(:all)
    queries = (1..30).map { |i| ["SELECT #{"c" * i} FROM t", []] }
    run_request(duration_ms: 90, queries: queries) do |trace|
      trace.sql("SELECT slow FROM t", [], mono(trace, 0), 500.0)
    end
    close_minute
    sample = samples.first
    assert_equal 8, sample["spans"].size
    assert_equal 31, sample["spans_total"]
    assert_equal 23, sample["spans_dropped"]
    assert_includes sample["spans"].map { |s| s["name"] }, "SELECT slow FROM t"
    assert_equal sample["spans"].map { |s| s["start_offset_ms"] }, sample["spans"].map { |s| s["start_offset_ms"] }.sort
  end

  def test_nested_spans_get_a_depth
    sampling(:all)
    run_request(duration_ms: 60) do |trace|
      trace.render_begin
      trace.sql("SELECT 1 FROM x", [], mono(trace, 0.01), 10.0)
      sleep 0.05
      trace.render_end("#{::Rails.root}/app/views/a.erb")
    end
    close_minute
    by_kind = samples.first["spans"].to_h { |s| [s["kind"], s["depth"]] }
    assert_equal({"render" => 0, "sql" => 1}, by_kind)
  end

  def test_a_sample_is_at_most_16_kb
    sampling(:all)
    long = "SELECT " + (1..400).map { |i| "col_#{i}" }.join(", ") + " FROM t"
    run_request(duration_ms: 90) do |trace|
      12.times { |i| trace.sql(long, [], mono(trace, i * 0.01), 200.0) }
    end
    close_minute
    sample = samples.first
    assert_operator JSON.generate(sample).bytesize, :<=, Perf::MAX_SAMPLE_BYTES
    assert_operator sample["spans"].size, :<=, 8
  end

  # --- sampling levels ------------------------------------------------------------------------

  def test_above_p95_waits_for_history_then_keeps_only_the_slow_tail
    sampling(:above_p95)
    25.times { run_request(duration_ms: 20) }
    run_request(duration_ms: 18) # not above p95 (25 ms bucket)
    run_request(duration_ms: 400) # above
    close_minute
    kept = samples
    assert_equal 1, kept.size
    assert_equal 400.0, kept.first["duration_ms"]
  end

  def test_above_p95_never_samples_an_endpoint_it_has_barely_seen
    run_request(duration_ms: 4000)
    close_minute
    assert_empty samples
  end

  def test_all_keeps_the_slowest_of_each_endpoint_per_minute
    sampling(:all)
    run_request(name: "A#a", duration_ms: 10)
    run_request(name: "A#a", duration_ms: 90)
    run_request(name: "A#a", duration_ms: 30)
    run_request(name: "B#b", duration_ms: 5)
    close_minute
    got = samples.to_h { |s| [s["name"], s["duration_ms"]] }
    assert_equal({"A#a" => 90.0, "B#b" => 5.0}, got)
  end

  def test_all_keeps_three_per_endpoint_in_the_first_minutes_after_boot
    sampling(:all)
    perf.instance_variable_set(:@booted_at, T0.to_f)
    5.times { |i| run_request(name: "A#a", duration_ms: 10 + i) }
    close_minute
    assert_equal [12.0, 13.0, 14.0], samples.map { |s| s["duration_ms"] }.sort
    # Past the deploy window it is one.
    @now += Perf::DEPLOY_WINDOW_SECONDS
    5.times { |i| run_request(name: "A#a", duration_ms: 10 + i) }
    close_minute
    after = perf.payload(nil)[:section]["samples"].select { |s| s["minute"] == Time.at((@now.to_i / 60 - 1) * 60).utc.strftime("%Y-%m-%dT%H:%M:00Z") }
    assert_equal [14.0], after.map { |s| s["duration_ms"] }
  end

  def test_slowest_keeps_only_a_few_per_hour
    sampling(:slowest)
    %w[A B C D E].each_with_index { |n, i| run_request(name: "#{n}#x", duration_ms: 10 * (i + 1)) }
    run_request(name: "F#x", duration_ms: 5)
    close_minute
    assert_equal %w[C#x D#x E#x], samples.map { |s| s["name"] }.sort
  end

  def test_at_most_twenty_samples_a_minute
    sampling(:all)
    30.times { |i| run_request(name: "C#{i}#x", duration_ms: 10) }
    close_minute
    assert_equal 20, samples.size
  end

  # --- the batch ------------------------------------------------------------------------------

  def test_the_reporter_sends_the_performance_section_with_a_batch_id_and_clears_it
    sampling(:all)
    run_request(duration_ms: 40, queries: [["SELECT 1 FROM a", []]])
    @reporter.flush
    assert_empty @calls # the minute is still open
    close_minute
    assert_equal 0, @reporter.flush # nothing queued: the count is of items
    body = @calls.first
    assert_match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/, body["batch_id"])
    section = body["performance"]
    assert_equal 1, section["schema"]
    assert_equal 60, section["window_seconds"]
    assert_equal %w[endpoints jobs n_plus_one samples schema window_seconds], section.keys.sort
    assert_equal 1, section["endpoints"].size
    assert_equal 1, section["samples"].size
    refute body.key?("errors")
    @reporter.flush
    assert_equal 1, @calls.size, "the same minutes are not sent twice"
  end

  def test_a_failed_send_is_retried_with_the_same_batch_id_and_body
    sampling(:all)
    run_request(duration_ms: 40)
    close_minute
    @responses << Response.new(503, {}, nil)
    @reporter.flush
    @now += 120
    @reporter.flush
    assert_equal 2, @calls.size
    assert_equal @calls[0], @calls[1]
  end

  def test_nothing_is_sent_while_sampling_is_off
    sampling(:all)
    run_request(duration_ms: 40)
    close_minute
    sampling(:off)
    @reporter.flush
    assert_empty @calls
  end

  def test_the_section_is_cut_to_64_kb_and_the_cut_is_counted
    sampling(:all)
    big = "SELECT " + (1..120).map { |i| "col_#{i}" }.join(", ") + " FROM t"
    18.times do |i|
      run_request(name: "Big#{i}#x", duration_ms: 90) do |trace|
        8.times { |k| trace.sql(big + k.to_s * 3, [], mono(trace, k * 0.01), 200.0) }
      end
    end
    close_minute
    section = perf.payload(nil)[:section]
    assert_operator JSON.generate(section).bytesize, :<=, 48 * 1024
    assert_operator section["samples"].size, :<, 18
    assert_equal 18, section["endpoints"].size
  end

  def test_a_batch_holds_at_most_twenty_samples_and_thirty_hints
    sampling(:all)
    2.times do
      25.times do |i|
        queries = (1..6).map { |k| ["SELECT * FROM t#{i} WHERE id = $1", bind(k)] }
        run_request(name: "C#{i}#x", duration_ms: 10 + i, queries: queries)
      end
      close_minute
    end
    section = perf.payload(nil)[:section]
    assert_equal 20, section["samples"].size
    assert_equal 30, section["n_plus_one"].size
  end

  def test_samples_in_the_first_fifteen_minutes_after_boot_are_marked_as_a_deploy_window
    sampling(:all)
    perf.instance_variable_set(:@booted_at, T0.to_f - 600)
    run_request(duration_ms: 30)
    perf.instance_variable_set(:@booted_at, T0.to_f - 1000)
    run_request(name: "Other#x", duration_ms: 30)
    close_minute
    by_name = samples.to_h { |s| [s["name"], s["deploy_window"]] }
    assert_equal({"PostsController#show" => true, "Other#x" => false}, by_name)
  end

  def test_sqlcommenter_tag_comments_are_stripped
    base = 'SELECT "accounts".* FROM "accounts" LIMIT ?'
    assert_equal base, Perf.normalize_sql(%q(SELECT "accounts".* FROM "accounts" LIMIT 1 /*application='Shop'*/), :postgres)
    assert_equal base, Perf.normalize_sql(%q(SELECT "accounts".* FROM "accounts" LIMIT 1 /*application='Shop',controller='hooks',action='create'*/), :postgres)
    assert_equal base, Perf.normalize_sql(%q(/*action='x',job='Y'*/ SELECT "accounts".* FROM "accounts" LIMIT 1), :postgres)
    assert_equal base, Perf.normalize_sql(%q(SELECT "accounts".* FROM "accounts" LIMIT 1 /*application='Shop'*/;), :postgres)
    assert_equal base, Perf.normalize_sql('SELECT "accounts".* FROM "accounts" LIMIT 1 /*application:Shop*/', :postgres)
  end

  PG_BRACKET_CASES = {
    %q(SELECT "shops".* FROM "shops" WHERE "shops"."tags" = '[]') => 'SELECT "shops".* FROM "shops" WHERE "shops"."tags" = ?',
    %q(SELECT COUNT(*) FROM "shops" WHERE "note" NOT LIKE '[x%') => 'SELECT COUNT(*) FROM "shops" WHERE "note" NOT LIKE ?',
    %q(SELECT "shops".* FROM "shops" WHERE "name" = '#tag') => 'SELECT "shops".* FROM "shops" WHERE "name" = ?',
    %q(SELECT "shops".* FROM "shops" WHERE "name" = 'a`b') => 'SELECT "shops".* FROM "shops" WHERE "name" = ?'
  }.freeze

  BYTEA_HEX_CASES = {
    %q(INSERT INTO "outbox_messages" ("created_at","channel","payload","channel_hash") VALUES ('2026-01-01 00:00:00', '\x70726f6265', '\x7b2261223a317d', 123)) =>
      'INSERT INTO "outbox_messages" ("created_at","channel","payload","channel_hash") VALUES (?)',
    %q(SELECT "t".* FROM "t" WHERE "t"."blob" = '\x') => 'SELECT "t".* FROM "t" WHERE "t"."blob" = ?',
    %q(SELECT "t".* FROM "t" WHERE "t"."blob" = '\xDEADBEEF01') => 'SELECT "t".* FROM "t" WHERE "t"."blob" = ?'
  }.freeze

  def test_postgres_bytea_hex_literals_are_normalised
    BYTEA_HEX_CASES.each do |sql, expected|
      out = Perf.normalize_sql(sql, :postgres)
      assert_equal expected, out, sql
      refute_includes out, "'"
      refute_includes out, "\\"
      refute_match(/(?<![A-Za-z0-9_])\d/, out)
    end
  end

  SCS_JOB_INSERT = %q(INSERT INTO "jobs" ("class_name", "arguments", "queue_name") VALUES ('BroadcastJob', '{"html":"<div class=\"x\">caf\u00e9</div>"}', 'default') RETURNING "id")

  def test_standard_conforming_strings_lets_backslash_and_non_ascii_literals_normalise
    sql = SCS_JOB_INSERT.gsub("\\u00e9", "\u00e9")
    out = Perf.normalize_sql(sql, :postgres_scs)
    assert_equal 'INSERT INTO "jobs" ("class_name", "arguments", "queue_name") VALUES (?) RETURNING "id"', out
    refute_includes out, "'"
    refute_includes out, "\\"
    assert out.ascii_only?
    refute_match(/(?<![A-Za-z0-9_])\d/, out)
    assert_equal out, Perf.sql_text(sql, :postgres_scs)
    assert_equal "[query withheld]", Perf.normalize_sql(sql, :postgres)
    assert_equal "[query withheld]", Perf.normalize_sql(sql, :mysql)
  end

  def test_a_semicolon_inside_a_string_or_comment_is_not_a_second_statement
    %i[postgres mysql sqlite postgres_scs].each do |dialect|
      assert_equal "SELECT * FROM posts WHERE body = ?", Perf.normalize_sql("SELECT * FROM posts WHERE body = 'a&nbsp;b; c'", dialect), dialect.to_s
      assert_equal "SELECT * FROM posts WHERE id = ? ;", Perf.normalize_sql("SELECT * FROM posts WHERE id = 1 ;", dialect), dialect.to_s
      assert_equal "[query withheld]", Perf.normalize_sql("SELECT 1; SET application_name = 'y'", dialect), dialect.to_s
      assert_equal "[query withheld]", Perf.normalize_sql("SELECT 'a;b'; SET application_name = 'y'", dialect), dialect.to_s
      refute_match(/secret/, Perf.normalize_sql("SELECT * FROM t WHERE a = 'x;secret' AND b = 'y'", dialect))
    end
    assert_equal "SELECT * FROM t WHERE a = ?", Perf.normalize_sql("SELECT * FROM t WHERE a = 7 /* a; b */", :postgres)
  end

  def test_escape_and_unicode_forms_and_bare_backslashes_stay_withheld_with_standard_conforming_strings
    [
      %q(SELECT * FROM t WHERE a = E'\'' AND b = 'secret'),
      %q(SELECT * FROM t WHERE a = e'\'' OR b = 'secret'),
      %q(SELECT * FROM t WHERE a = E'plain'),
      %q(SELECT U&'\x41'),
      %q(SELECT $1E'\'', 'clinical_notes'),
      %q(SELECT "a\b" FROM t),
      %q(SELECT set_config('standard_conforming_strings', 'on', false), 'a\'b', 'clinical_notes'),
      %q(SELECT * FROM t WHERE a = 'x' /* \ */),
      %q(SELECT * FROM t WHERE a = U&'d\0061t' ),
      %q(SELECT * FROM t WHERE a = u&'plain'),
      %q(SELECT U&"d\0061t" FROM t),
      %q(SELECT * FROM t WHERE a = 1 \ 2),
      %q(SELECT * FROM t WHERE a = 'x' \ 'secret'),
      "SELECT \u00e9 FROM t",
      "SELECT * FROM t WHERE \u00e9 = 'x'",
      "SELECT * FROM t WHERE a = $a$sec\u00e9ret$a$"
    ].each do |sql|
      assert_equal "[query withheld]", Perf.normalize_sql(sql, :postgres_scs), sql
    end
  end

  def test_keywords_ending_in_e_are_not_escape_prefixes_and_quoted_names_may_be_non_ascii
    assert_equal "SELECT DATE?", Perf.normalize_sql("SELECT DATE'2026-12-15'", :postgres_scs)
    assert_equal "SELECT * FROM t WHERE a LIKE?", Perf.normalize_sql("SELECT * FROM t WHERE a LIKE'x\\y'", :postgres_scs)
    assert_equal "SELECT ? FROM t", Perf.normalize_sql("SELECT \"caf\u00e9\" FROM t", :postgres_scs)
  end

  def test_statements_that_can_change_the_mode_are_not_relaxed
    long = "SELECT 'a\\'b', 'clinical_notes', '#{"x" * 5000}', set_config('standard_conforming_strings', 'on', false)"
    assert_equal :postgres, Perf.checked_dialect(long, :postgres_scs)
    assert_equal :postgres_scs, Perf.checked_dialect("SELECT 'a\\b'", :postgres_scs)
    assert_equal :postgres, Perf.checked_dialect("SELECT 'a\\'b', 'n'; RESET ALL", :postgres_scs)
    assert_equal :postgres, Perf.checked_dialect("SELECT 'a\\'b'; SELECT 1", :postgres_scs)
    assert_equal :postgres_scs, Perf.checked_dialect("SELECT 'a\\b';", :postgres_scs)
    assert_equal :mysql, Perf.checked_dialect(long, :mysql)
    assert_equal "[query withheld]", Perf.normalize_sql("SELECT 'x', '#{"y" * 5000}'", :postgres_scs)
  end

  def test_non_utf8_non_ascii_sql_is_withheld_not_raised_in_relaxed_mode
    sql = "SELECT * FROM t WHERE a = '\u00e9'".encode("ISO-8859-1")
    assert_equal "[query withheld]", Perf.normalize_sql(sql, :postgres_scs)
    assert_equal "[query withheld]", Perf.normalize_sql(sql.b, :postgres_scs)
  end

  def test_random_literals_with_quotes_and_backslashes_never_leak_with_standard_conforming_strings
    rng = Random.new(42)
    alphabet = ["a", "Z", "q", "7", "'", "''", "\\", "\u00e9", " ", "\"", "x", ";", "-", "/", "*", "$", "E", "&"]
    400.times do
      body = Array.new(rng.rand(1..12)) { alphabet[rng.rand(alphabet.size)] }.join
      secret = "s3cr3t#{rng.rand(1000)}"
      sql = %(SELECT * FROM t WHERE a = '#{body.gsub("'", "''")}' AND b = '#{secret}')
      escaped = body.gsub("'", "''")
      [sql, %(INSERT INTO t (a) VALUES ('#{escaped}'), ('#{secret}'))].each do |q|
        out = Perf.normalize_sql(q, :postgres_scs)
        refute_includes out, secret, q
        next if out == "[query withheld]"

        assert out.ascii_only?, q
        refute_match(/['\\]|(?<![A-Za-z0-9_])\d/, out, q)
      end
    end
  end

  def test_dialect_of_reads_standard_conforming_strings_from_the_connection
    klass = Class.new do
      def initialize(value) = (@raw = Struct.new(:v) { def parameter_status(_) = v }.new(value))
      attr_reader :raw
      def raw_connection = @raw
    end
    Object.const_set(:PostgreSQLAdapterProbe, klass) unless Object.const_defined?(:PostgreSQLAdapterProbe)
    assert_equal :postgres_scs, Perf.dialect_of(PostgreSQLAdapterProbe.new("on"))
    assert_equal :postgres, Perf.dialect_of(PostgreSQLAdapterProbe.new("off"))
    assert_equal :postgres, Perf.dialect_of(PostgreSQLAdapterProbe.new(nil))
    sticky = PostgreSQLAdapterProbe.new("off")
    assert_equal :postgres, Perf.dialect_of(sticky)
    sticky.raw.v = "on"
    assert_equal :postgres, Perf.dialect_of(sticky), "a connection seen off is never relaxed"
  end

  def test_bytea_hex_lookalikes_and_other_backslashes_stay_withheld
    [
      %q(SELECT * FROM t WHERE a = '\x7g'),
      %q(SELECT * FROM t WHERE a = '\x41\'),
      %q(SELECT * FROM t WHERE a = E'\x41'),
      %q(SELECT * FROM t WHERE a = '\x41' AND b = 'q\'' ),
      %q(SELECT * FROM t WHERE a = 'it''\x41'),
      %q(SELECT * FROM t WHERE a = 'x\'),
      %q(SELECT * FROM t WHERE a = '\''),
      %q(SELECT * FROM t WHERE a = 1 \ 2),
      %q(SELECT * FROM t WHERE a = '\x41' \ b)
    ].each do |sql|
      assert_equal "[query withheld]", Perf.normalize_sql(sql, :postgres), sql
    end
    %i[mysql sqlite].each do |d|
      assert_equal "[query withheld]", Perf.normalize_sql(%q(SELECT * FROM t WHERE a = '\x41'), d), d.to_s
    end
  end

  def test_postgres_brackets_hashes_and_backticks_in_literals_are_normalised
    PG_BRACKET_CASES.each do |sql, expected|
      out = Perf.normalize_sql(sql, :postgres)
      assert_equal expected, out, sql
      refute_includes out, "'"
      refute_match(/(?<![A-Za-z0-9_])\d/, out)
      assert_equal expected, Perf.sql_text(sql, :postgres)
    end
  end

  def test_the_same_statements_stay_withheld_on_mysql_and_sqlite
    PG_BRACKET_CASES.each_key do |sql|
      %i[mysql sqlite].each do |d|
        assert_equal "[query withheld]", Perf.normalize_sql(sql, d), "#{d}: #{sql}"
      end
    end
  end

  def test_postgres_array_syntax_is_kept_without_values
    sql = %q(INSERT INTO "events" ("name") VALUES ('a') ON CONFLICT ("name") WHERE ((name)::text = ANY (ARRAY[('first_one'::character varying)::text, ('second_two'::character varying)::text])))
    out = Perf.normalize_sql(sql, :postgres)
    assert_equal 'INSERT INTO "events" ("name") VALUES (?) ON CONFLICT ("name") WHERE ((name)::text = ANY (ARRAY[(?::character varying)::text, (?::character varying)::text]))', out
    refute_includes out, "'"
    refute_match(/(?<![A-Za-z0-9_])\d/, out)
    assert_equal "[query withheld]", Perf.normalize_sql(%q(SELECT ARRAY['a'] WHERE x = '#a'), :sqlite)
    assert_equal "SELECT ARRAY [?]", Perf.normalize_sql("SELECT ARRAY ['a']", :postgres)
    assert_equal "SELECT ARRAY[[?], [?]]", Perf.normalize_sql("SELECT ARRAY[['a'], ['b']]", :postgres)
    ["SELECT [a'b], 'sEcReT'", "SELECT ARRAY[[a'b], 'sEcReT']", "SELECT ARRAY[a'b], 'sEcReT', 'x]'", "SELECT ARRAY[::text'b], 'sEcReT', 'x]'", "SELECT ARRAY[1'b], 'sEcReT', 'x]'", "SELECT ARRAY[1'b], '::clinical_record', ']'", "SELECT ARRAY[1'b], 'true', ']'", "SELECT ARRAY['b], '::clinical_record]'", "SELECT ARRAY[a'b], 'sEcReT', 'x]', '[x'", "SELECT ARRAY['a'], [b'c], 'sEcReT'", "SELECT `a'b`, 'sEcReT'", "SELECT 1 # c'\n, 'sEcReT'"].each do |bad|
      assert_equal "[query withheld]", Perf.normalize_sql(bad, :postgres), bad
    end
    assert_equal "[query withheld]", Perf.normalize_sql("SELECT ARRAY[1] -- a\nWHERE x = 'v'", :postgres)
  end

  def test_sqlcommenter_comments_with_unsafe_values_stay_withheld
    ["a*/b", "a\\b", 'a"b', "a/b", "a''b", "a'b'c", "a' 'b"].each do |v|
      out = Perf.normalize_sql(%(SELECT * FROM t WHERE id = 1 /*application='#{v}'*/))
      assert_equal "[query withheld]", out
    end
  end

  def test_string_literal_holding_a_fake_comment_does_not_leak
    secret = "sEcReT"
    ["SELECT '/*a=''b''*/'", "SELECT '/*a=''#{secret}''*/'", "SELECT '#{secret}' /*a='b'*/ , '/*x='"].each do |sql|
      out = Perf.normalize_sql(sql)
      refute_includes out, secret
      refute_includes out, "''b''"
    end
    assert_includes ["SELECT ?", "[query withheld]"], Perf.normalize_sql("SELECT '/*a=''b''*/'")
  end

  def test_other_quoting_forms_are_removed_or_the_text_is_withheld
    secret = "visit " + "notes"
    assert_equal "[query withheld]", Perf.normalize_sql("SELECT $$#{secret}$$")
    assert_equal "[query withheld]", Perf.normalize_sql("SELECT $tag$#{secret}$tag$")
    assert_equal "SELECT ? FROM t", Perf.normalize_sql("SELECT \"#{secret}\" FROM t")
    refute_includes Perf.normalize_sql("SELECT 'unterminated #{secret}"), secret
    refute_includes Perf.normalize_sql("SELECT $$unterminated #{secret}"), secret
    with_dialect(:mysql) do
      assert_equal "SELECT ?", Perf.normalize_sql('SELECT "bob"')
      assert_equal "SELECT ? FROM t", Perf.normalize_sql("SELECT 1 # #{secret}\nFROM t")
      refute_includes Perf.normalize_sql("SELECT 'it\\'s', '#{secret}'"), secret
    end
    with_dialect(:sqlite) do
      assert_equal "SELECT ?", Perf.normalize_sql('SELECT "private_note_42"')
      out = Perf.normalize_sql("SELECT [a'b], 'clinical " + "notes' FROM [t]")
      refute_includes out, "clinical"
      assert_includes ["[query withheld]", "SELECT ? FROM [t]"], out
    end
    with_dialect(:mysql) do
      out = Perf.normalize_sql("SELECT `a'b`, 'clinical " + "notes' FROM `t`")
      refute_includes out, "clinical"
      assert_includes ["[query withheld]", "SELECT ? FROM `t`"], out
    end
    with_dialect(:postgres) do
      assert_equal 'SELECT "name" FROM "users"', Perf.normalize_sql('SELECT "name" FROM "users"')
      assert_equal "[query withheld]", Perf.normalize_sql("SELECT 'C:\\', '#{secret}'")
    end
  end

  def test_backslash_statements_are_withheld_on_every_dialect
    secret = "clinical " + "notes"
    %i[postgres mysql sqlite other].each do |d|
      assert_equal "[query withheld]", Perf.normalize_sql("SELECT 'C:\\', '#{secret}'", d)
    end
  end

  def test_unicode_dollar_quote_tags_are_removed
    secret = "private visit " + "notes"
    refute_includes Perf.normalize_sql("SELECT $\u00e9$#{secret}$\u00e9$", :postgres), secret
    refute_includes Perf.sql_text("SELECT $\u00e9$#{secret}$\u00e9$", :postgres), secret
  end

  def test_the_dialect_comes_from_the_connection_that_ran_the_statement
    secret = "clinical_" + "notes"
    sampling(:all)
    run_request(duration_ms: 50) do |trace|
      trace.sql(%(SELECT "#{secret}" FROM t), [], mono(trace, 0), 5.0, :mysql)
      trace.sql(%(SELECT "name" FROM "users"), [], mono(trace, 0.01), 4.0, :postgres)
    end
    close_minute
    names = samples.first["spans"].map { |s| s["name"] }
    refute(names.any? { |n| n.include?(secret) })
    assert_includes names, 'SELECT "name" FROM "users"'
    assert_equal :mysql, Perf.dialect_of(Class.new { def self.name = "ActiveRecord::ConnectionAdapters::Mysql2Adapter" }.new)
  end

  def test_a_completion_without_a_start_does_not_take_the_enclosing_trace
    sampling(:all)
    outer = Perf.start_trace(:request)
    stranger = Object.new
    assert_nil Perf.take_trace(owner: stranger)
    assert_same outer, Perf.current_trace
    job = Object.new
    Perf.start_trace(:job, job)
    refute_nil Perf.take_trace(owner: job)
    assert_same outer, Perf.current_trace
  ensure
    Perf.take_trace
  end

  def test_sqlite_comments_do_not_nest_but_postgres_comments_do
    secret = "clinical " + "notes"
    sql = "SELECT /* outer /* inner */ '*/', '#{secret}'"
    with_dialect(:sqlite) { refute_includes Perf.sql_text(sql, :sqlite), secret }
    refute_includes Perf.sql_text(sql, :mysql), secret
    assert_equal "SELECT ? FROM t", Perf.normalize_sql("SELECT /* a /* b */ c */ 1 FROM t", :postgres)
  end

  def test_postgres_arrays_are_not_bracket_identifiers
    secret = "clinical " + "notes"
    refute_includes Perf.sql_text("SELECT ARRAY[']', '#{secret}']", :postgres), secret
  end

  def test_exponent_separators_are_removed
    assert_equal "SELECT ?", Perf.normalize_sql("SELECT 12345e0_0", :postgres)
  end

  def test_unrelated_withheld_statements_are_not_an_n_plus_one
    queries = (1..6).map { |i| ["SELECT * FROM t#{i} WHERE a = 'x\\y'", []] }
    run_request(queries: queries)
    close_minute
    assert_empty perf.payload(nil)[:section]["n_plus_one"]
  end

  def test_literals_changing_next_to_a_constant_bind_are_an_n_plus_one
    queries = (1..6).map { |i| ["SELECT * FROM c WHERE post_id = #{i} AND visible = $1", bind(true)] }
    run_request(queries: queries)
    close_minute
    assert_equal 6, perf.payload(nil)[:section]["n_plus_one"].first["distinct_binds"]
  end

  def test_nested_renders_are_not_counted_twice
    trace = Perf.start_trace(:job)
    trace.render_begin
    trace.render_begin
    sleep 0.02
    trace.render_end("_p.erb")
    sleep 0.02
    trace.render_end("a.erb")
    assert_operator trace.view_ms, :>=, 38.0
    assert_operator trace.view_ms, :<, 38.0 + 60.0
  ensure
    Perf.take_trace
  end

  def test_a_trace_that_crossed_a_disable_gives_no_timings
    sampling(:all)
    trace = Perf.start_trace(:request)
    trace.render_begin
    sleep 0.005
    trace.render_end("a.erb")
    perf.discard!
    Perf.take_trace
    assert_equal [3.0, 0.0, 0.0], perf.finish(trace, name: "A#a", duration_ms: 30, db_ms: 3.0, view_ms: 5.0)
  end

  def test_replacing_a_sample_frees_its_slot_in_the_hourly_quota
    sampling(:slowest)
    [100, 200, 300].each { |ms| run_request(name: "A#x", duration_ms: ms) }
    run_request(name: "B#x", duration_ms: 90)
    close_minute
    assert_equal %w[A#x B#x], samples.map { |s| s["name"] }.sort
  end

  def test_postgres_backticks_and_mysql_double_dash_follow_each_dialect
    secret = "clinical " + "notes"
    refute_includes Perf.sql_text("SELECT ` 'a`b', '#{secret}'", :postgres), secret
    refute_includes Perf.sql_text("SELECT 1--'first line\n#{secret}' AS n", :mysql), secret
    assert_equal "SELECT ? FROM t", Perf.normalize_sql("SELECT 1 -- note\nFROM t", :mysql)
  end

  # Property-style: whatever tricky statement a literal sits in, on any dialect, the literal never
  # appears in the text that would be sent (span text or hint query).
  def test_no_literal_survives_any_statement_shape_on_any_dialect
    rng = Random.new(20_261_209)
    shapes = [
      "SELECT '%s'", "SELECT 'a', '%s'", "SELECT $$%s$$", "SELECT $t$%s$t$", "SELECT $\u00e9$%s$\u00e9$",
      "SELECT /* ' */ '%s'", "SELECT '/*', '%s'", "SELECT '*/', '%s' /* x */", "SELECT /* a /* b */ '%s' */ 1",
      "SELECT 1 -- c\r, '%s'", "SELECT 1 -- c\n, '%s'", "SELECT 1--'x\n%s'", "SELECT 1 # c\n, '%s'",
      "SELECT `a'b`, '%s'", "SELECT [a'b], '%s'", "SELECT ARRAY[']', '%s']", "SELECT ` 'a`b', '%s'",
      "SELECT \"%s\"", "SELECT '%s' AS \"x\"", "SELECT 'it''s', '%s'", "SELECT 'C:\\', '%s'", "SELECT E'\\'', '%s'",
      "SELECT * FROM t WHERE a = '%s' AND b IN ('%s', 'x')", "INSERT INTO t VALUES ('%s', 1), ('%s', 2)",
      "SELECT 'unterminated %s", "SELECT $$unterminated %s", "SELECT /* unterminated '%s'",
      "SELECT '%s' /* a */ -- b\r\n, '%s'", "SELECT x'%s', N'%s', B'%s'", "SELECT q'(%s)'", "SELECT q'[%s]'", "SELECT q'{%s}'", "SELECT U&'%s'", "SELECT N'%s'",
      "SELECT $\u00b2$%s$\u00b2$", "SELECT $\u00e9x$%s$\u00e9x$", "SELECT $a\u00e9$%s$a\u00e9$"
    ]
    200.times do
      secret = "zq" + rng.bytes(6).unpack1("H*") + %w[notes visit record].sample(random: rng)
      shape = shapes.sample(random: rng)
      sql = shape.gsub("%s", secret)
      %i[postgres mysql sqlite other].each do |dialect|
        next if dialect == :postgres && shape == "SELECT \"%s\"" # a double-quoted name is an identifier there

        assert_includes [true], !Perf.sql_text(sql, dialect).include?(secret), "#{dialect}: #{sql.inspect}"
        assert_includes [true], !Perf.hint_query(sql, dialect).include?(secret), "#{dialect}: #{sql.inspect}"
      end
    end
  end

  def test_an_unknown_dialect_sends_no_sql_text_but_still_groups_shapes
    secret = "clinical " + "notes"
    assert_equal "[query withheld]", Perf.sql_text("SELECT q'(#{secret})'", :other)
    assert_equal "[query withheld]", Perf.hint_query("SELECT 1", :other)
    queries = (1..6).map { |i| ["SELECT * FROM c WHERE post_id = #{i}", []] }
    trace = Perf.start_trace(:request)
    queries.each_with_index { |(q, b), i| trace.sql(q, b, mono(trace, i * 0.001), 1.0, :other) }
    Perf.take_trace
    hint = perf.send(:trace_hints, trace).first
    assert_equal 6, hint["repeats"]
    assert_equal "[query withheld]", hint["query"]
  end

  def test_dollar_signs_and_non_ascii_withhold_the_statement
    assert_equal "[query withheld]", Perf.normalize_sql("SELECT $\u00b2$private$\u00b2$", :postgres)
    assert_equal "[query withheld]", Perf.normalize_sql("SELECT $a$private$a$", :postgres)
    assert_equal "[query withheld]", Perf.normalize_sql("SELECT caf\u00e9 FROM t", :mysql)
    assert_equal "SELECT * FROM t WHERE a = ?", Perf.normalize_sql("SELECT * FROM t WHERE a = $1", :postgres)
  end

  def test_only_data_statements_carry_text
    secret = "private_visit_" + "notes"
    ["SET application_name = #{secret}", "SHOW #{secret}", "PRAGMA #{secret} = 1", "CALL do_it(#{secret})",
      "BEGIN", "COMMIT", "SAVEPOINT #{secret}", "EXPLAIN SELECT 1", "CREATE TABLE #{secret} (id int)", "VACUUM #{secret}"].each do |sql|
      %i[postgres mysql sqlite other].each do |d|
        assert_equal "[query withheld]", Perf.sql_text(sql, d), "#{d}: #{sql}"
        assert_equal "[query withheld]", Perf.hint_query(sql, d), "#{d}: #{sql}"
      end
    end
    ["SELECT 1", "insert into t values (1)", "UPDATE t SET a = 1", "DELETE FROM t", "WITH x AS (SELECT 1) SELECT * FROM x",
      "(SELECT 1)", "/* tag */ SELECT 1", "MERGE INTO t USING s ON 1=1 WHEN MATCHED THEN DELETE"].each do |sql|
      refute_equal "[query withheld]", Perf.sql_text(sql, :postgres), sql
    end
  end

  def test_a_withheld_span_keeps_its_duration
    sampling(:all)
    run_request(duration_ms: 50) { |t| t.sql("SET application_name = x", [], mono(t, 0), 7.0) }
    close_minute
    span = samples.first["spans"].first
    assert_equal "[query withheld]", span["name"]
    assert_equal 7.0, span["duration_ms"]
  end

  def test_a_statement_with_a_semicolon_in_it_is_withheld
    assert_equal "[query withheld]", Perf.sql_text("SELECT 1; SET application_name = secretvalue", :postgres)
    assert_equal "SELECT ?", Perf.sql_text("SELECT 'a;b'", :postgres), "a semicolon inside a string is not a second statement"
    refute_equal "[query withheld]", Perf.sql_text("SELECT 1;", :postgres)
    refute_equal "[query withheld]", Perf.sql_text("SELECT 1 ;  ", :postgres)
  end

  def test_disabling_clears_trace_timings_but_keeps_the_health_counts
    sampling(:all)
    run_request(duration_ms: 40, view_ms: 9.0, queries: [["SELECT 1", []]])
    perf.discard!
    close_minute
    entry = Upstate::Rails.rollup.snapshot_closed.values.first.fetch("PostsController#show")
    assert_equal 1, entry["count"]
    assert_equal 40.0, entry["total_ms"]
    assert_equal 0.0, entry["view_ms"]
    assert_equal 0.0, entry["http_ms"]
    assert_equal Array.new(12, 0).tap { |b| b[3] = 1 }, entry["buckets"]
  end

  def test_ip_literal_hosts_are_sent_as_ip_and_hostnames_are_kept
    {"10.0.0.7" => "GET [ip]", "2001:db8::1" => "GET [ip]", "[2001:db8::1]" => "GET [ip]", "::ffff:192.0.2.1" => "GET [ip]",
     "[::ffff:192.0.2.1]" => "GET [ip]", "fe80::1%eth0" => "GET [ip]", "2130706433" => "GET [ip]", "0x7f.1" => "GET [ip]",
     "api.example.com" => "GET api.example.com", "db1" => "GET db1", "v6.example.com" => "GET v6.example.com"}.each do |host, want|
      assert_equal want, Perf.http_name("GET", host), host
    end
    sampling(:all)
    run_request(duration_ms: 50) { |t| t.http("POST 192.0.2.9", mono(t, 0), 5.0) }
    close_minute
    assert_equal "POST [ip]", samples.first["spans"].first["name"]
  end

  def test_a_job_run_inside_a_render_does_not_count_its_view_time_twice
    outer = Perf.start_trace(:job)
    outer.render_begin
    inner = Perf.start_trace(:job)
    inner.render_begin
    sleep 0.02
    inner.render_end("m.erb")
    Perf.take_trace
    outer.render_end("o.erb")
    elapsed_floor = 18.0
    assert_operator outer.view_ms, :>=, elapsed_floor
    assert_operator outer.view_ms, :<, 2 * 20.0 + 40.0
  ensure
    Perf.take_trace
  end

  def test_binary_octal_and_underscored_numbers_are_removed
    assert_equal "SELECT ?", Perf.normalize_sql("SELECT 0b101101, 12_345, 0o755, 1_0.5_0e3")
  end

  def test_comment_markers_inside_quotes_do_not_expose_what_follows
    secret = "clinical " + "notes"
    out = Perf.normalize_sql(%q(SELECT '/*' AS "*/", ') + secret + %q('))
    refute_includes out, secret
    assert_equal "SELECT ? FROM t", Perf.normalize_sql("SELECT 1 /* x */ FROM t")
  end

  def test_pending_detail_from_before_a_disable_and_re_enable_is_not_resent
    sampling(:all)
    @reporter.enqueue({"kind" => "request", "class" => "Boom", "message" => "m", "at" => "2026-12-03T10:15:00Z"})
    run_request(duration_ms: 40)
    close_minute
    @responses << Response.new(503, {}, nil)
    @reporter.flush
    perf.discard!
    Upstate::Rails.config.errors = true
    @now += 700
    @reporter.flush
    refute @calls[1].key?("performance")
    assert_equal 1, @calls[1]["errors"].size
    assert_equal @calls[0]["batch_id"], @calls[1]["batch_id"]
    assert(@calls[2..].all? { |c| c["performance"].nil? || c["performance"]["samples"].empty? })
  end

  def test_comments_and_numeric_forms_are_removed
    secret = "private " + "words"
    assert_equal "SELECT ? FROM t", Perf.normalize_sql("SELECT /* a /* #{secret} */ #{secret} */ 1 FROM t", :postgres)
    refute_includes Perf.normalize_sql("SELECT 1 /* #{secret}", :postgres), secret
    assert_equal "SELECT * FROM totals WHERE amount = ? AND flags = ? AND r = ?",
      Perf.normalize_sql("SELECT * FROM totals WHERE amount = 1e6 AND flags = 0xDEADBEEF AND r = .5e-3")
  end

  def test_detail_from_a_trace_that_crossed_a_disable_is_dropped
    sampling(:all)
    trace = Perf.start_trace(:request)
    perf.discard!
    Perf.take_trace
    perf.finish(trace, name: "A#a", duration_ms: 30)
    close_minute
    assert_nil perf.payload(nil)
  end

  def test_a_snapshot_taken_across_a_discard_carries_the_old_epoch
    sampling(:all)
    run_request(duration_ms: 40)
    close_minute
    before = perf.epoch
    snapshot = perf.payload(nil)
    perf.discard!
    assert_equal before, snapshot[:epoch]
    refute_equal before, perf.epoch
  end

  def test_an_unnamed_job_does_not_leave_its_trace_behind
    Upstate::Rails.subscribe!
    sampling(:all)
    anon = Class.new(ActiveJob::Base).new
    n = ActiveSupport::Notifications
    n.instrument("perform_start.active_job", job: anon)
    n.instrument("perform.active_job", job: anon) {}
    assert_nil Perf.current_trace
  end

  def test_a_forked_child_sends_nothing_inherited
    sampling(:all)
    run_request(duration_ms: 40)
    close_minute
    perf.instance_variable_set(:@pid, Process.pid + 1)
    Upstate::Rails.rollup.instance_variable_set(:@pid, Process.pid + 1)
    assert_nil perf.payload(nil)
  end

  def with_dialect(name)
    saved = Perf.instance_variable_get(:@dialect)
    Perf.instance_variable_set(:@dialect, name)
    yield
  ensure
    Perf.instance_variable_set(:@dialect, saved)
  end

  def test_prepared_statements_are_grouped_by_shape
    sql = ->(n) { "SELECT * FROM c WHERE id IN (#{(1..n).map { |i| "$#{i}" }.join(", ")})" }
    queries = (1..6).map { |i| [sql.call(1 + i % 2), bind(i)] }
    run_request(queries: queries)
    close_minute
    assert_equal 6, perf.payload(nil)[:section]["n_plus_one"].first["repeats"]
  end

  def test_a_huge_statement_is_cut_when_it_arrives
    trace = Perf.start_trace(:request)
    trace.sql("INSERT INTO t VALUES " + ("(1, 'x'), " * 500_000), [], mono(trace, 0), 5.0)
    assert_operator trace.spans.first[1].bytesize, :<=, Perf::MAX_RAW_SQL_BYTES
    assert_operator trace.queries.values.first[3].bytesize, :<=, Perf::MAX_RAW_SQL_BYTES
  ensure
    Perf.take_trace
  end

  def test_a_nested_trace_gives_the_outer_one_back
    sampling(:all)
    outer = Perf.start_trace(:request)
    inner = Perf.start_trace(:job)
    inner.sql("SELECT 1", [], mono(inner, 0), 7.0)
    assert_same inner, Perf.take_trace
    assert_same outer, Perf.current_trace
    assert_in_delta 7.0, outer.db_ms, 0.001
    assert_same outer, Perf.take_trace
    assert_nil Perf.current_trace
  end

  def test_a_nested_start_while_off_pairs_with_its_take
    sampling(:all)
    outer = Perf.start_trace(:request)
    Upstate::Rails::Settings.instance.instance_variable_set(:@sampling, :off)
    Perf.start_trace(:job)
    assert_nil Perf.take_trace
    assert_same outer, Perf.current_trace
  ensure
    Perf.take_trace
  end

  def test_job_view_time_is_the_templates_minus_their_queries
    trace = Perf.start_trace(:job)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    trace.render_begin
    trace.render_begin
    300.times { trace.sql("SELECT 1", [], mono(trace, 0.001), 0.01) }
    trace.render_end("_p.erb")
    sleep 0.02
    trace.render_end("a.erb")
    elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0
    assert_operator trace.view_ms, :>=, 15.0
    assert_operator trace.view_ms, :<=, elapsed
    assert_in_delta 3.0, trace.db_ms, 0.001
    assert(trace.spans.any? { |sp| sp[0] == :render })
  end

  def test_slowest_sends_at_most_three_in_an_hour_across_minutes
    sampling(:slowest)
    sent = 0
    6.times do |i|
      run_request(name: "E#{i}#x", duration_ms: 10 * (i + 1))
      close_minute
      result = perf.payload(nil)
      count = result ? result[:section]["samples"].size : 0
      perf.release(@now.to_i / 60 - 1, count)
      sent += count
    end
    assert_equal 3, sent
  end

  def test_the_minute_cap_holds_in_the_deploy_window
    sampling(:all)
    perf.instance_variable_set(:@booted_at, T0.to_f)
    30.times { |i| 3.times { |k| run_request(name: "D#{i}#x", duration_ms: 10 + k) } }
    close_minute
    assert_equal 20, samples.size
  end

  def test_a_retry_waiting_when_performance_goes_off_is_resent_without_it
    sampling(:all)
    @reporter.enqueue({"kind" => "request", "class" => "Boom", "message" => "m", "at" => "2026-12-03T10:15:00Z"})
    run_request(duration_ms: 40)
    close_minute
    @responses << Response.new(503, {}, nil)
    @reporter.flush
    assert @calls.first["performance"]
    sampling(:off)
    Upstate::Rails.config.errors = true
    @now += 700
    @reporter.flush
    retry_body = @calls.last
    refute retry_body.key?("performance")
    assert_equal 1, retry_body["errors"].size
    assert_equal @calls.first["batch_id"], retry_body["batch_id"]
  end

  def test_minutes_dropped_with_a_stripped_retry_are_not_resent_when_performance_returns
    sampling(:all)
    @reporter.enqueue({"kind" => "request", "class" => "Boom", "message" => "m", "at" => "2026-12-03T10:15:00Z"})
    run_request(duration_ms: 40)
    close_minute
    @responses << Response.new(503, {}, nil)
    @reporter.flush
    sampling(:off)
    Upstate::Rails.config.errors = true
    @now += 30
    @reporter.flush
    refute @calls.last.key?("performance")
    sampling(:all)
    run_request(duration_ms: 40)
    @now += 60
    @reporter.flush
    dropped_minute = @calls.first.dig("performance", "endpoints", 0, "minute")
    assert dropped_minute
    rows = @calls.last.dig("performance", "endpoints") || []
    assert_empty rows.select { |r| r["minute"] == dropped_minute }
  end

  def test_a_forked_child_starts_clean
    sampling(:all)
    run_request(duration_ms: 40)
    perf.instance_variable_set(:@pid, Process.pid + 1)
    run_request(name: "Z#z", duration_ms: 1)
    close_minute
    assert_equal ["Z#z"], samples.map { |s| s["name"] }
  end

  def test_failures_inside_the_subscribers_never_reach_the_app
    Upstate::Rails.subscribe!
    sampling(:all)
    ActiveSupport::Notifications.instrument("start_processing.action_controller", {})
    ActiveSupport::Notifications.instrument("sql.active_record", sql: 42, binds: Object.new) {}
    ActiveSupport::Notifications.instrument("render_template.action_view", {}) {}
    ActiveSupport::Notifications.instrument("process_action.action_controller", controller: "A", action: "b", status: 200) {}
    assert_nil Perf.current_trace
  end
end
