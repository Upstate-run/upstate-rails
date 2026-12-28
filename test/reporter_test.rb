# frozen_string_literal: true

require "test_helper"
require "zlib"
require "stringio"

class ReporterTest < Minitest::Test
  Response = Struct.new(:status, :headers, :body)

  def setup
    @now = Time.at(1_800_000_000)
    @calls = []
    @responses = []
    sender = lambda do |gz|
      @calls << JSON.parse(Zlib::GzipReader.new(StringIO.new(gz)).read)
      r = @responses.shift || Response.new(202, {}, nil)
      [r.status, r.headers, r.body]
    end
    @reporter = Upstate::Rails::Reporter.new(sender: sender, clock: -> { @now }, thread: false)
    @saved_role = Upstate::Rails.config.role
    Upstate::Rails.config.role = "web"
    # The thread sends only while error reporting is on.
    @saved_errors = Upstate::Rails.config.instance_variable_get(:@errors)
    @saved_token = ENV["UPSTATE_HEALTH_TOKEN"]
    Upstate::Rails.config.errors = true
    ENV["UPSTATE_HEALTH_TOKEN"] = "tok_test_value"
  end

  def teardown
    Upstate::Rails.config.role = @saved_role
    Upstate::Rails.config.errors = @saved_errors
    ENV["UPSTATE_HEALTH_TOKEN"] = @saved_token
  end

  def item(n = 1)
    {"kind" => "request", "class" => "Boom#{n}", "message" => "m", "at" => "2026-12-03T10:15:00Z"}
  end

  def err(code, details = nil) = {"error" => {"code" => code, "details" => details}}

  def test_sends_gzip_json_in_the_contract_shape
    @reporter.enqueue(item)
    assert_equal 1, @reporter.flush
    body = @calls.first
    assert_equal 1, body["schema"]
    assert_equal({"name" => "upstate-rails", "version" => Upstate::Rails::VERSION}, body["reporter"])
    assert_match(/\A[A-Za-z0-9_.\-]{1,64}\z/, body["hostname"])
    assert_equal "web", body["role"]
    assert_equal 1, body["errors"].size
    refute body.key?("job_runs")
  end

  # A pushed report counts its process by the same rule as the settings check.
  def test_the_body_counts_no_process_for_a_young_or_one_off_command
    running = Upstate::Rails::Running
    [[10, false, nil], [120, true, nil], [120, false, "migration"]].each do |age, one_off, expected|
      @calls.clear
      Upstate::Rails.config.role = "migration"
      running.stub(:uptime, age) do
        running.stub(:one_off?, one_off) do
          @reporter.enqueue(item)
          assert_equal 1, @reporter.flush
        end
      end
      body = @calls.first
      assert body.key?("process")
      expected ? assert_equal(expected, body["process"]) : assert_nil(body["process"])
      assert_equal "migration", body["role"]
    end
  end

  def test_body_version_follows_the_documented_order
    names = %w[UPSTATE_REVISION APP_VERSION KAMAL_VERSION REVISION]
    names.each_with_index do |name, i|
      env = names.to_h { |n| [n, nil] }.merge(names[i..].to_h { |n| [n, "from-#{n}"] })
      env[names[i]] = "  from-#{name}  "
      with_env(env) do
        @calls.clear
        @reporter.enqueue(item)
        @reporter.flush
      end
      assert_equal "from-#{name}", @calls.first["version"]
    end
  end

  def test_body_version_only_revision_set
    with_env("UPSTATE_REVISION" => nil, "APP_VERSION" => "", "KAMAL_VERSION" => nil, "REVISION" => "abc123") do
      @reporter.enqueue(item)
      @reporter.flush
    end
    assert_equal "abc123", @calls.first["version"]
  end

  def test_batches_of_fifty_and_queue_is_bounded_dropping_oldest
    60.times { |i| @reporter.enqueue(item(i)) }
    @reporter.flush
    assert_equal [50, 10], @calls.map { |c| c["errors"].size }

    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { [503, {}, nil] }, clock: -> { @now }, thread: false)
    # the per-minute cap (200) counts the overflow instead of queueing it
    300.times { |i| reporter.enqueue(item(i)) }
    assert_equal 200, reporter.queue_size
    assert_equal 100, reporter.dropped
  end

  def test_queue_cap_drops_oldest_when_full
    sender = ->(_) { [503, {"retry-after" => "10"}, nil] }
    reporter = Upstate::Rails::Reporter.new(sender: sender, clock: -> { @now }, thread: false)
    3.times do |minute|
      @now += 60
      200.times { |i| reporter.enqueue(item(minute * 1000 + i)) }
    end
    assert_equal 500, reporter.queue_size
    assert_equal 100, reporter.dropped
  end

  def test_dropped_count_is_reported
    reporter = Upstate::Rails::Reporter.new(sender: ->(gz) { @calls << JSON.parse(Zlib::GzipReader.new(StringIO.new(gz)).read); [202, {}, nil] }, clock: -> { @now }, thread: false)
    205.times { |i| reporter.enqueue(item(i)) }
    reporter.flush
    assert_equal({"errors" => 5}, @calls.first["dropped"])
  end

  def test_429_waits_retry_after_doubles_and_keeps_the_batch
    @responses = [Response.new(429, {"retry-after" => "60"}, err("rate_limited")), Response.new(429, {"retry-after" => "60"}, err("rate_limited"))]
    @reporter.enqueue(item)
    @reporter.flush
    assert_equal 1, @reporter.queue_size
    @reporter.flush # inside the wait: nothing sent
    assert_equal 1, @calls.size
    @now += 61
    @reporter.flush
    assert_equal 2, @calls.size
    @now += 100 # doubled wait is 120
    @reporter.flush
    assert_equal 2, @calls.size
    @now += 30
    @reporter.flush
    assert_equal 3, @calls.size
    assert_equal 0, @reporter.queue_size
  end

  def test_503_retries_after_ten_seconds_and_backoff_is_capped
    sender = ->(_) { [503, {}, nil] }
    reporter = Upstate::Rails::Reporter.new(sender: sender, clock: -> { @now }, thread: false)
    reporter.enqueue(item)
    12.times do
      reporter.flush
      @now += 700
    end
    assert_operator reporter.instance_variable_get(:@retry_at), :<=, @now.to_f + 700
    assert_equal 1, reporter.queue_size
  end

  def test_network_errors_back_off_without_raising
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { raise Errno::ECONNREFUSED }, clock: -> { @now }, thread: false)
    reporter.enqueue(item)
    assert_equal 0, reporter.flush
    assert_equal 1, reporter.queue_size
  end

  def test_401_stops_until_restart
    @responses = [Response.new(401, {}, err("invalid_credential"))]
    @reporter.enqueue(item)
    @reporter.flush
    assert_equal "unauthorized", @reporter.halted
    refute @reporter.enqueue(item)
    assert_equal 0, @reporter.queue_size
    assert_equal 1, @calls.size
  end

  def test_403_drops_and_retries_at_most_every_ten_minutes
    @responses = [Response.new(403, {}, err("reporting_disabled"))]
    @reporter.enqueue(item)
    @reporter.flush
    assert @reporter.paused?
    refute @reporter.enqueue(item)
    @now += 599
    assert @reporter.paused?
    @now += 2
    refute @reporter.paused?
    assert @reporter.enqueue(item)
    @reporter.flush
    assert_equal 2, @calls.size
  end

  def test_422_unsupported_schema_stops_and_invalid_report_drops_without_retry
    @responses = [Response.new(422, {}, err("invalid_report", {"path" => "errors[0].class", "reason" => "too long"}))]
    @reporter.enqueue(item)
    @reporter.flush
    assert_nil @reporter.halted
    assert_equal 0, @reporter.queue_size
    assert_equal 1, @calls.size

    @responses = [Response.new(422, {}, err("unsupported_schema"))]
    @reporter.enqueue(item)
    @reporter.flush
    assert_equal "unsupported_schema", @reporter.halted
  end

  def test_400_and_413_drop_without_retry
    [400, 413].each do |status|
      calls_before = @calls.size
      @responses = [Response.new(status, {}, nil)]
      @reporter.enqueue(item)
      @reporter.flush
      assert_equal calls_before + 1, @calls.size
      assert_equal 0, @reporter.queue_size
    end
  end

  def test_oversized_batch_is_split_once
    big = ->(n) { item(n).merge("message" => SecureRandom.hex(500), "frames" => Array.new(40) { |i| {"path" => SecureRandom.hex(40), "in_app" => true, "line" => i} }) }
    reporter = Upstate::Rails::Reporter.new(sender: ->(gz) { @calls << gz.bytesize; [202, {}, nil] }, clock: -> { @now }, thread: false)
    stub_const = Upstate::Rails::Reporter
    stub_const.send(:remove_const, :MAX_WIRE_BYTES)
    stub_const.const_set(:MAX_WIRE_BYTES, 2000)
    begin
      4.times { |n| reporter.enqueue(big.call(n)) }
      reporter.flush
      assert_operator @calls.size, :>=, 2
    ensure
      stub_const.send(:remove_const, :MAX_WIRE_BYTES)
      stub_const.const_set(:MAX_WIRE_BYTES, 256 * 1024)
    end
  end

  def test_worker_roles_push_closed_job_run_minutes_once_and_web_does_not
    rollup = Upstate::Rails::ActionRollup.new(clock: -> { @now }, dir: Dir.mktmpdir)
    rollup.record("ReportJob", 12, 0, false)
    rollup.record("ReportJob", 700, 0, true)
    @now += 120
    Upstate::Rails.stub(:job_rollup, rollup) do
      @reporter.flush # web role: nothing
      assert_empty @calls

      Upstate::Rails.config.role = "job"
      @reporter.flush
      run = @calls.first["job_runs"].first
      assert_equal "job", @calls.first["role"]
      assert_match(/:00Z\z/, run["minute"])
      item = run["items"].first
      assert_equal ["ReportJob", 2, 1], [item["name"], item["count"], item["errors"]]
      assert_equal 12, item["duration_buckets"].size
      @reporter.flush
      assert_equal 1, @calls.size
    end
  end

  def test_real_thread_sends_in_background_without_blocking_the_caller
    sent = Queue.new
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { sent << 1; [202, {}, nil] })
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    50.times { |i| reporter.enqueue(item(i)) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.5
    Timeout.timeout(5) { sent.pop }
    reporter.stop
  end

  def test_a_hanging_sender_does_not_block_enqueue
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { sleep 5 })
    reporter.enqueue(item)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    100.times { |i| reporter.enqueue(item(i)) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.5
    Thread.new { reporter.stop }
  end

  def test_backing_off_with_a_full_queue_does_not_spin
    calls = Queue.new
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { calls << 1; [503, {}, nil] })
    60.times { |i| reporter.enqueue(item(i)) }
    sleep 0.5
    assert_equal 1, calls.size
    reporter.stop
  end

  def test_failed_split_halves_are_requeued_not_lost_and_the_second_waits
    big = ->(n) { item(n).merge("message" => SecureRandom.hex(500), "frames" => Array.new(40) { |i| {"path" => SecureRandom.hex(40), "in_app" => true, "line" => i} }) }
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { @calls << 1; [503, {}, nil] }, clock: -> { @now }, thread: false)
    Upstate::Rails::Reporter.send(:remove_const, :MAX_WIRE_BYTES)
    Upstate::Rails::Reporter.const_set(:MAX_WIRE_BYTES, 2000)
    begin
      4.times { |n| reporter.enqueue(big.call(n)) }
      reporter.flush
      assert_equal 1, @calls.size, "the second half must not be sent during backoff"
      assert_equal 4, reporter.queue_size
    ensure
      Upstate::Rails::Reporter.send(:remove_const, :MAX_WIRE_BYTES)
      Upstate::Rails::Reporter.const_set(:MAX_WIRE_BYTES, 256 * 1024)
    end
  end

  def test_deliberately_dropped_batches_consume_the_dropped_count
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { @calls << 1; [400, {}, nil] }, clock: -> { @now }, thread: false)
    205.times { |i| reporter.enqueue(item(i)) }
    reporter.flush
    assert_equal 0, reporter.dropped
    assert_equal 4, @calls.size # four batches of 50 (200 is the per-minute cap); no dropped-only loop
  end

  def test_job_runs_report_classes_cut_by_the_top_25
    rollup = Upstate::Rails::ActionRollup.new(clock: -> { @now }, dir: Dir.mktmpdir)
    30.times { |i| rollup.record("Job#{i}", 5, 0, false) }
    @now += 120
    Upstate::Rails.stub(:job_rollup, rollup) do
      Upstate::Rails.config.role = "job"
      @reporter.flush
    end
    run = @calls.first["job_runs"].first
    assert_equal 25, run["items"].size
    assert_equal 5, run["dropped"]
  end

  def frames_item(n, message = "m")
    item(n).merge("message" => message, "frames" => [{"path" => "app/a.rb", "fn" => "A#b", "line" => 3, "in_app" => true}])
  end

  def test_identical_errors_fold_into_one_item_with_a_count
    5.times { @reporter.enqueue(frames_item(1)) }
    @reporter.enqueue(frames_item(1, "other"))
    @reporter.enqueue(frames_item(2))
    assert_equal 3, @reporter.queue_size
    @reporter.flush
    errors = @calls.first["errors"]
    assert_equal 3, errors.size
    assert_equal 5, errors.find { |e| e["class"] == "Boom1" && e["message"] == "m" }["count"]
    refute errors.find { |e| e["class"] == "Boom2" }.key?("count")
  end

  def test_identical_errors_from_different_actions_or_workers_stay_separate
    with_ctx = ->(ctx) { frames_item(1).merge("context" => ctx) }
    2.times { @reporter.enqueue(with_ctx.call("controller_action" => "A#one")) }
    @reporter.enqueue(with_ctx.call("controller_action" => "B#two"))
    @reporter.enqueue(with_ctx.call("worker" => "SomeJob"))
    @reporter.enqueue(with_ctx.call("worker" => "OtherJob"))
    assert_equal 4, @reporter.queue_size
    @reporter.flush
    counts = @calls.first["errors"].map { |e| e["count"] }
    assert_equal [2, nil, nil, nil], counts
  end

  def test_over_the_cap_a_waiting_error_still_counts_and_a_new_one_is_dropped
    200.times { |i| @reporter.enqueue(frames_item(i)) }
    30.times { @reporter.enqueue(frames_item(7)) }
    10.times { |i| @reporter.enqueue(frames_item(1000 + i)) }
    assert_equal 200, @reporter.queue_size
    assert_equal 10, @reporter.dropped
    while @reporter.queue_size > 0 && @reporter.flush > 0; end
    errors = @calls.flat_map { |c| c["errors"] || [] }
    assert_equal 31, errors.find { |e| e["class"] == "Boom7" }["count"]
    assert_nil errors.find { |e| e["class"] == "Boom1000" }
    assert_equal 10, @calls.first["dropped"]["errors"]
  end

  def test_a_failed_send_is_resent_unchanged_with_the_same_batch_id_and_later_repeats_follow
    @responses << Response.new(503, {"retry-after" => "10"}, nil)
    4.times { @reporter.enqueue(frames_item(1)) }
    @reporter.flush
    assert_equal 1, @reporter.queue_size
    @now += 60
    @reporter.enqueue(frames_item(1))
    assert_equal 2, @reporter.queue_size
    @reporter.flush
    assert_equal 4, @calls[1]["errors"].first["count"]
    assert_equal @calls[0], @calls[1]
    assert_match(/\A\h{8}-\h{4}-4\h{3}-[89ab]\h{3}-\h{12}\z/, @calls[0]["batch_id"])
    assert_nil @calls.last["errors"].first["count"]
    refute_equal @calls[0]["batch_id"], @calls.last["batch_id"]
  end

  def test_split_halves_get_their_own_batch_ids_and_a_retried_half_keeps_its_id
    big = ->(n) { item(n).merge("message" => SecureRandom.hex(500), "frames" => Array.new(40) { |i| {"path" => SecureRandom.hex(40), "in_app" => true, "line" => i} }) }
    @responses << Response.new(202, {}, nil) << Response.new(503, {}, nil)
    Upstate::Rails::Reporter.send(:remove_const, :MAX_WIRE_BYTES)
    Upstate::Rails::Reporter.const_set(:MAX_WIRE_BYTES, 2000)
    begin
      4.times { |n| @reporter.enqueue(big.call(n)) }
      @reporter.flush
      @now += 60
      @reporter.flush
      ids = @calls.map { |c| c["batch_id"] }
      assert_equal 3, ids.size
      assert_equal ids[1], ids[2], "the retried half keeps its id"
      refute_equal ids[0], ids[1]
    ensure
      Upstate::Rails::Reporter.send(:remove_const, :MAX_WIRE_BYTES)
      Upstate::Rails::Reporter.const_set(:MAX_WIRE_BYTES, 256 * 1024)
    end
  end

  def test_repeats_from_another_hour_stay_separate_items
    @reporter.enqueue(frames_item(1))
    @reporter.enqueue(frames_item(1).merge("at" => "2026-12-03T11:00:00Z"))
    @reporter.enqueue(frames_item(1).merge("at" => "2026-12-03T10:59:00Z"))
    assert_equal 2, @reporter.queue_size
  end

  def test_errors_without_in_app_frames_fold_only_when_their_top_frames_match
    lib = ->(fn) { item(1).merge("frames" => [{"path" => "gem:x", "fn" => fn, "line" => 1, "in_app" => false}]) }
    @reporter.enqueue(lib.("X.a"))
    @reporter.enqueue(lib.("X.a"))
    @reporter.enqueue(lib.("X.b"))
    assert_equal 2, @reporter.queue_size
  end

  def test_evicting_a_folded_item_counts_every_occurrence_as_dropped
    sender = ->(_) { [503, {"retry-after" => "10"}, nil] }
    reporter = Upstate::Rails::Reporter.new(sender: sender, clock: -> { @now }, thread: false)
    100.times { reporter.enqueue(frames_item(0)) }
    3.times do |minute|
      @now += 60
      200.times { |i| reporter.enqueue(frames_item(1 + minute * 1000 + i)) }
    end
    # the folded item stands for 100 occurrences, plus 100 single items evicted after it
    assert_equal 200, reporter.dropped
  end

  def test_job_run_names_are_cut_to_the_contract_and_unusable_ones_skipped
    rollup = Upstate::Rails::ActionRollup.new(clock: -> { @now }, dir: Dir.mktmpdir)
    rollup.record("My Job é", 5, 0, false)
    rollup.record("My_Job__", 5, 0, true)
    rollup.record("a" * 300, 5, 0, false)
    @now += 120
    Upstate::Rails.stub(:job_rollup, rollup) do
      Upstate::Rails.config.role = "job"
      @reporter.flush
    end
    names = @calls.first["job_runs"].first["items"].map { |i| i["name"] }
    assert names.all? { |n| n.match?(/\A[\w:#\/.\-]{1,200}\z/) }, names.inspect
    merged = @calls.first["job_runs"].first["items"].find { |i| i["name"] == "My_Job__" }
    assert_equal [2, 1], [merged["count"], merged["errors"]]
  end

  def test_job_name_sanitiser
    assert_equal "A_B::C#d/e.f-g", Upstate::Rails::Scrubber.job_name("A B::C#d/e.f-g")
    assert_nil Upstate::Rails::Scrubber.job_name("")
    assert_nil Upstate::Rails::Scrubber.job_name(nil)
    assert_equal 200, Upstate::Rails::Scrubber.job_name("x" * 400).bytesize
  end

  def test_stop_does_not_flush_on_the_way_out
    sent = Queue.new
    reporter = Upstate::Rails::Reporter.new(sender: ->(_) { sent << 1; [202, {}, nil] })
    reporter.enqueue(item)
    reporter.stop
    assert_equal 0, sent.size
  end

  def test_exit_flush_skips_when_a_flush_is_in_flight
    lock = @reporter.instance_variable_get(:@flush_lock)
    @reporter.enqueue(item)
    lock.lock
    Thread.new { @reporter.flush_at_exit }.join
    lock.unlock
    assert_empty @calls
  end

  def test_retry_after_accepts_http_dates
    date = (@now + 300).utc.httpdate
    @responses = [Response.new(503, {"retry-after" => date}, err("unavailable"))]
    @reporter.enqueue(item)
    @reporter.flush
    @now += 200
    @reporter.flush
    assert_equal 1, @calls.size
    @now += 101
    @reporter.flush
    assert_equal 2, @calls.size
  end
end
