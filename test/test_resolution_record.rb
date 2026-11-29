# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../lib/tournaments'
require_relative '../lib/resolution_record'

class TestResolutionRecord < Minitest::Test
  FIXTURE = File.expand_path('fixtures/resolved_posts.json', __dir__)
  NOW = Time.utc(2026, 11, 29, 12)

  def setup
    @posts = JSON.parse(File.read(FIXTURE)).to_h { |post| [post['id'], post] }
    @dir = Dir.mktmpdir
    @store = RunStore.new(root: @dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def build(id, **)
    ResolutionRecord.build(@posts.fetch(id), fetched_at: NOW, **)
  end

  # ─── record contents, per question type ──────────────────────────────────────

  def test_binary_record
    record = build(9001, tournaments: %w[minibench])
    assert_equal ResolutionRecord::SCHEMA_VERSION, record['schema_version']
    assert_equal '2026-11-29T12:00:00Z', record['fetched_at']
    assert_equal 9001, record['post_id']
    assert_equal 8001, record['question_id']
    assert_equal 'binary', record['type']
    assert_equal %w[minibench], record['tournaments']
    assert_equal 'resolved', record['status']
    assert_equal 'yes', record['resolution']
    assert_equal '2026-11-27T12:00:00Z', record['actual_resolve_time']
    assert_in_delta 12.5, record.dig('score_data', 'spot_peer_score')
    assert_in_delta 40.2, record.dig('score_data', 'baseline_score'), 0.001, 'keeps every score field returned'
    assert_equal [0.3, 0.7], record.dig('my_forecast', 'forecast_values')
    assert_equal 'recency_weighted', record['community_aggregate_method']
    assert_equal [0.62], record.dig('community_aggregate', 'centers')
    assert_equal 41, record.dig('community_aggregate', 'forecaster_count')
  end

  def test_numeric_record_keeps_scaling_to_read_the_cdf
    record = build(9002)
    assert_equal 'numeric', record['type']
    assert_equal 'resolved', record['status']
    assert_equal '42.5', record['resolution']
    assert_equal '42.5', record['resolution_label']
    assert_equal 100, record.dig('scaling', 'range_max')
    assert record.dig('scaling', 'open_upper_bound')
    assert_equal 5, record.dig('my_forecast', 'forecast_values').length
  end

  def test_discrete_record
    record = build(9003)
    assert_equal 'discrete', record['type']
    assert_equal 'resolved', record['status']
    assert_equal '3', record['resolution']
    assert_in_delta(-0.5, record.dig('scaling', 'range_min'))
    assert_in_delta 4.0, record.dig('score_data', 'spot_peer_score')
  end

  def test_aggregate_follows_the_questions_aggregation_method
    record = build(9003) # minibench-style: only `unweighted`
    assert_equal 'unweighted', record['community_aggregate_method']
    assert_equal 25, record.dig('community_aggregate', 'forecaster_count')
  end

  def test_aggregate_falls_back_to_whichever_method_is_present
    q = { 'aggregations' => { 'unweighted' => { 'latest' => { 'centers' => [0.5] } } } }
    assert_equal ['unweighted', { 'centers' => [0.5] }], ResolutionRecord.community_aggregate(q)
    assert_equal [nil, nil], ResolutionRecord.community_aggregate({})
  end

  def test_multiple_choice_record_keeps_options
    record = build(9004)
    assert_equal 'multiple_choice', record['type']
    assert_equal 'Option B', record['resolution']
    assert_equal 'Option B', record['resolution_label']
    assert_equal ['Option A', 'Option B', 'Option C'], record['options']
    assert_equal [0.2, 0.5, 0.3], record.dig('my_forecast', 'forecast_values')
  end

  def test_annulled_question_still_gets_a_record
    record = build(9005)
    assert_equal 'annulled', record['status']
    assert_equal 'annulled', record['resolution']
    assert_empty record['score_data']
    assert_equal [0.6, 0.4], record.dig('my_forecast', 'forecast_values')
  end

  def test_ambiguous_question_without_score_or_aggregate
    record = build(9006)
    assert_equal 'ambiguous', record['status']
    assert_nil record['score_data']
    assert_nil record['community_aggregate_method']
    assert_nil record['community_aggregate']
  end

  def test_record_is_json_round_trippable
    record = build(9004)
    assert_equal record, JSON.parse(JSON.generate(record))
  end

  # ─── status ─────────────────────────────────────────────────────────────────

  def test_status_mapping
    assert_equal 'resolved', ResolutionRecord.status('no')
    assert_equal 'resolved', ResolutionRecord.status(0)
    assert_equal 'resolved', ResolutionRecord.status('below_lower_bound')
    assert_equal 'annulled', ResolutionRecord.status('Annulled')
    assert_equal 'ambiguous', ResolutionRecord.status('ambiguous')
    assert_equal 'ambiguous', ResolutionRecord.status(-1), 'legacy binary encoding'
    assert_nil ResolutionRecord.status(nil)
  end

  def test_every_fixture_status_is_known
    statuses = @posts.each_value.map { |post| ResolutionRecord.build(post)['status'] }
    assert_empty statuses - ResolutionRecord::STATUSES
    assert_equal ResolutionRecord::STATUSES.sort, statuses.uniq.sort
  end

  # ─── selection ──────────────────────────────────────────────────────────────

  def test_nightly_selection_keeps_only_the_last_three_days
    ids = ResolutionRecord.select(@posts.values, now: NOW).map { |post| post['id'] }
    assert_equal [9001, 9002, 9003, 9004, 9005], ids
  end

  def test_all_selects_every_resolved_post
    ids = ResolutionRecord.select(@posts.values, now: NOW, all: true).map { |post| post['id'] }
    assert_equal @posts.keys, ids
  end

  def test_window_is_configurable
    ids = ResolutionRecord.select(@posts.values, now: NOW, window_days: 1).map { |post| post['id'] }
    assert_equal [9004], ids
  end

  def test_selection_skips_unresolved_and_group_posts
    unresolved = { 'id' => 1, 'question' => { 'resolution' => nil, 'actual_resolve_time' => nil } }
    group = { 'id' => 2, 'group_of_questions' => {} }
    assert_empty ResolutionRecord.select([unresolved, group], now: NOW, all: true)
  end

  def test_selection_keeps_posts_without_a_resolve_time
    post = { 'id' => 3, 'question' => { 'resolution' => 'yes', 'actual_resolve_time' => nil } }
    assert_equal [post], ResolutionRecord.select([post], now: NOW)
  end

  # ─── merging tournaments ────────────────────────────────────────────────────

  def test_merge_records_a_post_once_with_every_tournament
    merged = ResolutionRecord.merge_by_post(
      'minibench' => [@posts[9001], @posts[9002]],
      'fall-futureeval-2026' => [@posts[9001]]
    )
    assert_equal [9001, 9002], merged.keys
    assert_equal %w[minibench fall-futureeval-2026], merged[9001][1]
    assert_equal %w[minibench], merged[9002][1]
  end

  # ─── storing ────────────────────────────────────────────────────────────────

  def test_save_writes_one_known_key_per_post_and_overwrites
    key = ResolutionRecord.save(@posts[9001], store: @store, fetched_at: NOW)
    assert_equal 'resolutions/9001.json', key
    later = ResolutionRecord.save(@posts[9001], store: @store, fetched_at: NOW + 86_400)
    assert_equal key, later
    assert_equal '2026-11-30T12:00:00Z', @store.get(key)['fetched_at']
    assert_equal %w[resolutions/9001.json], @store.list('resolutions')
  end

  def test_save_never_raises
    broken = Object.new
    def broken.put(*, **) = raise('disk full')
    key = nil
    _, err = capture_io { key = ResolutionRecord.save(@posts[9001], store: broken) }
    assert_nil key
    assert_match(/failed to save resolution record for 9001/, err)
  end

  def test_run_records_stay_immutable
    @store.put('runs/1/a.json', {})
    assert_raises(ArgumentError) { @store.put('runs/1/a.json', {}) }
  end

  # ─── tournaments ────────────────────────────────────────────────────────────

  def test_active_tournaments_match_tournament_workflow
    workflow = File.read(File.expand_path('../.github/workflows/tournament.yml', __dir__))
    assert_includes workflow, 'tournaments.json'
    assert_includes Tournaments::ACTIVE, 'minibench'
    assert(Tournaments::ACTIVE.all? { |slug| slug.match?(/\A[a-z0-9-]+\z/) }, 'slugs are URL-safe')
  end
end
