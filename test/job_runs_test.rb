# frozen_string_literal: true

require "test_helper"

class JobRunsTest < Minitest::Test
  Rollup = Upstate::Rails::ActionRollup
  Store = Upstate::Rails::ActionStore
  T0 = Time.utc(2026, 10, 21, 20, 0, 10)

  class ReportJob < ActiveJob::Base
    def perform(*) = nil
  end

  class FailingJob < ActiveJob::Base
    def perform(*) = raise("very secret message")
  end

  def setup
    @dir = Dir.mktmpdir("upstate-job-runs")
    @now = T0
    @old = Upstate::Rails.instance_variable_get(:@job_rollup)
    @old_actions = Upstate::Rails.instance_variable_get(:@rollup)
    Upstate::Rails.rollup = Rollup.new(clock: -> { @now }, dir: @dir)
    Upstate::Rails.job_rollup = Rollup.new(clock: -> { @now }, dir: @dir, kind: :jobs)
    Upstate::Rails.subscribe!
  end

  def teardown
    Upstate::Rails.unsubscribe!
    Upstate::Rails.job_rollup = @old
    Upstate::Rails.rollup = @old_actions
    FileUtils.remove_entry(@dir)
  end

  def snapshot
    @now += 60
    Upstate::Rails.job_rollup.snapshot_closed
  end

  def test_counts_runs_and_failures_per_class_without_arguments_or_errors
    ReportJob.perform_now("secret-argument", 42)
    ReportJob.perform_now
    assert_raises(RuntimeError) { FailingJob.perform_now("secret-argument") }

    closed = snapshot
    report = closed.values.first.fetch("JobRunsTest::ReportJob")
    failing = closed.values.first.fetch("JobRunsTest::FailingJob")
    assert_equal 2, report["count"]
    assert_equal 0, report["errors"]
    assert_equal 1, failing["count"]
    assert_equal 1, failing["errors"]
    assert_equal 12, report["buckets"].size
    assert_equal 2, report["buckets"].sum
    refute_includes JSON.generate(closed), "secret"
  end

  def test_job_runs_do_not_count_as_actions
    ReportJob.perform_now
    @now += 60
    assert_empty Upstate::Rails.rollup.snapshot_closed
  end

  def test_flush_writes_a_jobs_file_that_the_actions_merge_ignores
    ReportJob.perform_now
    @now += 60
    Upstate::Rails.job_rollup.flush!

    assert File.exist?(File.join(@dir, "jobs-#{Process.pid}.json"))
    refute File.exist?(File.join(@dir, "#{Process.pid}.json"))
    assert_empty Store.merged(now: @now, dir: @dir)

    merged = Store.merged(now: @now, dir: @dir, kind: :jobs)
    assert_equal 1, merged.size
    assert_equal "JobRunsTest::ReportJob", merged.first[:items].first[:name]
    assert_equal 0, merged.first[:dropped]
  end

  def test_health_reports_job_runs_without_db_ms
    # Health reads the default store directory, so this run writes there and cleans up.
    Upstate::Rails.job_rollup = Rollup.new(clock: -> { @now }, kind: :jobs)
    path = File.join(Store.dir, "jobs-#{Process.pid}.json")
    FileUtils.rm_f(path)
    ReportJob.perform_now
    assert_raises(RuntimeError) { FailingJob.perform_now }
    @now += 60

    _status, body = Upstate::Rails::Health.call(now: @now)
    assert_equal 1, body[:job_runs].size
    minute = body[:job_runs].first
    assert_equal 0, minute[:dropped]
    names = minute[:items].map { |i| i[:name] }.sort
    assert_equal %w[JobRunsTest::FailingJob JobRunsTest::ReportJob], names
    assert_equal %i[count duration_buckets errors name], minute[:items].first.keys.sort
    assert_equal [], body[:actions]
  ensure
    FileUtils.rm_f(path) if path
  end

  def test_sections_are_trimmed_to_a_byte_budget_newest_minutes_first
    health = Upstate::Rails::Health.new(@now)
    minutes = (1..10).map { |m| {minute: "m#{m}", items: [{name: "a" * 1_000}], dropped: 0} }

    assert_equal %w[m8 m9 m10], health.send(:budget, minutes, 3_500).map { |m| m[:minute] }
    assert_equal %w[m10], health.send(:budget, minutes, 10).map { |m| m[:minute] }
    assert_equal [], health.send(:budget, [], 10)
    assert_equal minutes, health.send(:budget, minutes)
  end

  def test_dropped_survives_the_per_process_cut_for_both_kinds
    {actions: Rollup.new(clock: -> { @now }, dir: @dir), jobs: Rollup.new(clock: -> { @now }, dir: @dir, kind: :jobs)}.each do |kind, rollup|
      30.times { |i| rollup.record("N#{i}", (i + 1) * 1.0, 0, false) }
      @now += 60
      rollup.flush!

      merged = Store.merged(now: @now, dir: @dir, kind: kind)
      assert_equal 25, merged.first[:items].size, kind
      assert_equal 5, merged.first[:dropped], kind
      @now -= 60
      FileUtils.rm_f(Dir.glob(File.join(@dir, "*.json")))
    end
  end

  def test_dropped_is_not_double_counted_across_processes
    minute = (T0.to_i / 60) - 1
    entries = (1..25).to_h { |i| ["A#{i}", {"count" => 1, "errors" => 0, "buckets" => [1] + [0] * 11, "db_ms" => 0.0, "total_ms" => i.to_f}] }
    [Process.pid, Process.ppid].each do |pid|
      File.write(File.join(@dir, "jobs-#{pid}.json"), JSON.generate("schema" => 1, "pid" => pid, "minutes" => {minute.to_s => entries}, "names" => {minute.to_s => 30}))
    end

    merged = Store.merged(now: T0, dir: @dir, kind: :jobs)
    assert_equal 25, merged.first[:items].size
    assert_equal 5, merged.first[:dropped], "the same 30 names in both processes are 5 dropped, not 10"
  end

  def test_read_only_health_omits_job_runs
    ReportJob.perform_now
    @now += 60
    _status, body = Upstate::Rails::Health.call(now: @now, read_only: true)
    assert_nil body[:job_runs]
  end

  def test_anonymous_job_classes_are_skipped
    klass = Class.new(ActiveJob::Base) { def perform(*) = nil }
    klass.perform_now
    assert_empty snapshot
  end
end
