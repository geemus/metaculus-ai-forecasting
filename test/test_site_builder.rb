# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../lib/site_builder'

class TestSiteBuilder < Minitest::Test
  PCT_KEYS = SiteBuilder::PERCENTILES.map(&:to_s)

  def setup
    @dir = Dir.mktmpdir
    @store = RunStore.new(root: File.join(@dir, 'store'))
    @out = File.join(@dir, 'site')
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def entry(value, cost: 0.01, content: 'reasoning', **extra)
    { 'choices' => [{ 'message' => { 'content' => content } }], 'model' => 'm/x', 'provider' => 'Host',
      'usage' => { 'cost' => cost, 'prompt_tokens' => 10, 'completion_tokens' => 5 }, 'value' => value }.merge(extra)
  end

  def run_record(post_id, at, type:, forecasts:, revisions:, consensus:, question: {}, test_question: false, **extra) # rubocop:disable Metrics/ParameterLists
    {
      'schema_version' => 1, 'status' => 'submitted', 'post_id' => post_id, 'test_question' => test_question,
      'recorded_at' => at, 'run' => { 'repository' => 'o/r', 'run_id' => '1' },
      'title' => "Q #{post_id}", 'type' => type, 'prompt_version' => 'abc123',
      'question' => { 'id' => post_id, 'question' => { 'type' => type }.merge(question) },
      'news' => { 'summary' => 'news', 'items' => { 'latest' => [{ 'eng_title' => 'A', 'article_url' => 'u' }], 'archive' => [] } },
      'research' => entry(nil, cost: 0.5),
      'stages' => {
        'forecast' => forecasts.transform_values { |v| entry(v) },
        'revision' => revisions.transform_values { |v| entry(v) },
        'consensus' => entry(consensus)
      },
      'mechanical_baseline' => 'Log-odds mean: x',
      'submission' => { 'forecast' => [], 'comment' => 'comment' }
    }.merge(extra.transform_keys(&:to_s))
  end

  def put_run(record)
    stamp = Time.parse(record['recorded_at']).utc.strftime('%Y%m%dT%H%M%SZ')
    @store.put("runs/#{record['post_id']}/#{stamp}-1-1.json", record)
  end

  def failure(post_id, at, test_question: false)
    { 'schema_version' => 1, 'status' => 'failed', 'post_id' => post_id, 'test_question' => test_question,
      'recorded_at' => at, 'run' => {}, 'failed_stages' => ['forecast'], 'error' => 'boom' }
  end

  def binary_run(at = '2026-11-01T00:00:00Z', consensus: 0.4, **)
    run_record(1, at, type: 'binary', forecasts: { 'openai' => 0.3, 'gemini' => 0.5 },
                      revisions: { 'openai' => 0.35, 'gemini' => 0.45 }, consensus: consensus, **)
  end

  def build(**)
    rows = SiteBuilder.build(store: @store, out: @out, **)['posts']
    [rows, ->(id) { JSON.parse(File.read(File.join(@out, 'data', 'posts', "#{id}.json"))) }]
  end

  def test_writes_app_and_index
    put_run(binary_run)
    build
    %w[index.html app.js app.css data/index.json data/posts/1.json].each do |path|
      assert File.exist?(File.join(@out, path)), path
    end
    index = JSON.parse(File.read(File.join(@out, 'data', 'index.json')))
    assert_equal([1], index['posts'].map { |p| p['post_id'] })
  end

  def test_pool_submission_is_what_the_list_shows
    run = binary_run('2026-11-01T00:00:00Z', consensus: 0.2)
    run['submitted_from'] = 'pool'
    run['stages']['pool'] = { 'value' => 0.3 }
    put_run(run)
    rows, post = build
    assert_in_delta 0.3, rows.first['submitted']
    assert_in_delta 0.2, rows.first['consensus']
    assert_equal 'pool', post.call(1)['latest']['submitted_from']
  end

  def test_latest_submitted_run_wins_and_history_is_kept
    put_run(binary_run('2026-11-01T00:00:00Z', consensus: 0.2))
    put_run(binary_run('2026-11-02T00:00:00Z', consensus: 0.4))
    put_run(failure(1, '2026-11-03T00:00:00Z'))
    rows, post = build
    row = rows.first
    assert_in_delta 0.4, row['consensus']
    assert_in_delta 0.4, row['submitted'], 1e-9, 'records before schema 3 submitted the consensus'
    assert_equal 3, row['runs']
    assert_equal 1, row['failed_runs']
    assert_equal 'failed', row['latest_status']
    assert_equal '2026-11-02T00:00:00Z', row['submitted_at']
    assert_equal(%w[submitted submitted failed], post.call(1)['runs'].map { |r| r['status'] })
    assert_equal ['forecast'], post.call(1)['runs'].last['failed_stages']
  end

  def test_post_with_only_failures_is_listed_without_detail
    put_run(failure(7, '2026-11-03T00:00:00Z'))
    rows, post = build
    assert_nil rows.first['submitted_at']
    assert_nil post.call(7)['latest']
  end

  def test_excludes_test_questions_unless_asked
    put_run(binary_run)
    put_run(run_record(578, '2026-11-01T00:00:00Z', type: 'binary', forecasts: {}, revisions: {}, consensus: 0.5, test_question: true))
    rows, = build
    assert_equal([1], rows.map { |r| r['post_id'] })
    rows, = build(include_tests: true)
    assert_equal [1, 578], rows.map { |r| r['post_id'] }.sort
  end

  def test_counts_say_what_was_read_and_excluded
    put_run(run_record(578, '2026-11-01T00:00:00Z', type: 'binary', forecasts: {}, revisions: {}, consensus: 0.5, test_question: true))
    put_run(failure(578, '2026-11-02T00:00:00Z', test_question: true))
    index = SiteBuilder.build(store: @store, out: @out)
    assert_empty index['posts']
    assert_equal({ 'run_records' => 2, 'resolution_records' => 0, 'test_posts' => 1, 'test_posts_excluded' => 1 }, index['counts'])
    assert_equal index['counts'], JSON.parse(File.read(File.join(@out, 'data', 'index.json')))['counts']
  end

  def test_stage_entries_are_compacted
    put_run(binary_run)
    _, post = build
    latest = post.call(1)['latest']
    revision = latest.dig('stages', 'revision', 'openai')
    assert_equal 'reasoning', revision['content']
    assert_equal 'Host', revision['host']
    assert_in_delta 0.35, revision['value']
    assert_in_delta 0.5 + (5 * 0.01), latest['cost']
    assert_equal [{ 'block' => 'latest', 'title' => 'A', 'url' => 'u', 'source' => nil, 'pub_date' => nil, 'summary' => nil }],
                 latest.dig('news', 'articles')
    assert_equal 'https://www.metaculus.com/questions/1/', latest.dig('question', 'url')
  end

  def test_binary_baseline_pools_revisions
    put_run(binary_run)
    _, post = build
    assert_in_delta Aggregation.pool_binary([0.35, 0.45], a: 1.0), post.call(1).dig('latest', 'baseline', 'value')
  end

  def test_baseline_uses_recorded_extremization
    put_run(binary_run(mechanical_baseline: 'Log-odds pool (extremization a=1.5): 40%'))
    _, post = build
    assert_in_delta Aggregation.pool_binary([0.35, 0.45], a: 1.5), post.call(1).dig('latest', 'baseline', 'value')
  end

  def test_numeric_baseline_and_community_percentiles
    xs = (0..200).map { |i| i * 0.5 } # 0..100
    cdf = xs.map { |x| x / 100.0 }
    pcts = ->(shift) { PCT_KEYS.to_h { |k| [k, k.to_f + shift] } }
    put_run(run_record(2, '2026-11-01T00:00:00Z', type: 'numeric',
                                                  forecasts: { 'openai' => pcts.call(0) }, revisions: { 'openai' => pcts.call(0), 'gemini' => pcts.call(10) },
                                                  consensus: pcts.call(4),
                                                  question: { 'scaling' => { 'range_min' => 0, 'range_max' => 100, 'continuous_range' => xs },
                                                              'aggregations' => { 'recency_weighted' => { 'latest' => { 'forecast_values' => cdf, 'forecaster_count' => 9 } } } }))
    _, post = build
    latest = post.call(2)['latest']
    assert_in_delta 55.0, latest.dig('baseline', 'value', '50')
    assert_in_delta 50.0, latest.dig('community', 'value', '50')
    assert_equal 9, latest.dig('community', 'forecaster_count')
    refute latest.dig('question', 'scaling').key?('continuous_range'), 'grid dropped from page data'
  end

  def test_multiple_choice_baseline_and_community
    options = %w[A B]
    put_run(run_record(3, '2026-11-01T00:00:00Z', type: 'multiple_choice',
                                                  forecasts: {}, revisions: { 'openai' => { 'A' => 0.6, 'B' => 0.4 }, 'gemini' => { 'A' => 0.6, 'B' => 0.4 } },
                                                  consensus: { 'A' => 0.6, 'B' => 0.4 },
                                                  question: { 'options' => options,
                                                              'aggregations' => { 'recency_weighted' => { 'latest' => { 'forecast_values' => [0.7, 0.3] } } } }))
    _, post = build
    latest = post.call(3)['latest']
    assert_in_delta 0.6, latest.dig('baseline', 'value', 'A')
    assert_equal({ 'A' => 0.7, 'B' => 0.3 }, latest.dig('community', 'value'))
  end

  def test_hidden_community_is_nil
    put_run(binary_run)
    _, post = build
    assert_nil post.call(1).dig('latest', 'community')
  end

  def test_resolution_joined_with_scores_and_outcome
    put_run(binary_run)
    @store.put('resolutions/1.json', {
                 'post_id' => 1, 'type' => 'binary', 'status' => 'resolved', 'resolution' => 'yes', 'resolution_label' => nil,
                 'tournaments' => ['minibench'], 'score_data' => { 'spot_peer_score' => 12.5, 'spot_baseline_score' => 40.0 },
                 'my_forecast' => { 'forecast_values' => [0.6, 0.4] }
               }, overwrite: true)
    rows, post = build
    row = rows.first
    assert_equal 1, row['outcome']
    assert_equal ['minibench'], row['tournaments']
    assert_in_delta 12.5, row['spot_peer_score']
    assert_in_delta 0.4, post.call(1).dig('resolution', 'my_forecast')
  end

  def test_outcome_by_type
    assert_equal 0, SiteBuilder.outcome('status' => 'resolved', 'type' => 'binary', 'resolution' => 'no')
    assert_in_delta 3.5, SiteBuilder.outcome('status' => 'resolved', 'type' => 'numeric', 'resolution' => '3.5')
    assert_nil SiteBuilder.outcome('status' => 'resolved', 'type' => 'numeric', 'resolution' => 'above_upper_bound')
    assert_equal 'B', SiteBuilder.outcome('status' => 'resolved', 'type' => 'multiple_choice', 'resolution' => 'B', 'resolution_label' => 'B')
    assert_nil SiteBuilder.outcome('status' => 'annulled', 'type' => 'binary', 'resolution' => 'annulled')
  end

  def test_unreadable_record_is_skipped
    put_run(binary_run)
    FileUtils.mkdir_p(File.join(@store.root, 'runs', '9'))
    File.write(File.join(@store.root, 'runs', '9', 'bad.json'), '{')
    rows = nil
    _, err = capture_io { rows, = build }
    assert_equal([1], rows.map { |r| r['post_id'] })
    assert_match(%r{skipping runs/9/bad.json}, err)
  end

  BRIEF = "## Base Rate\n#{'Evidence line. ' * 20}".strip.freeze
  SYSTEM = 'You are a superforecaster.'
  SHA = Digest::SHA256.hexdigest(SYSTEM)

  # A schema 2 stage entry: the request it was sent and the parser's repairs.
  def v2_entry(value, user: "Question.\n<research>\n#{BRIEF}\n</research>\nForecast.", repairs: [], sha: SHA)
    entry(value, 'system_prompt_sha' => sha, 'messages' => [{ 'role' => 'user', 'content' => user }],
                 'request' => { 'model' => 'm/x', 'temperature' => 0.2 }, 'repairs' => repairs)
  end

  def v2_run(at = '2026-11-01T00:00:00Z', prompt_version: 'abc123', forecast_repairs: [], consensus_sha: SHA)
    record = binary_run(at, schema_version: 2, prompt_version: prompt_version, system_prompts: { SHA => SYSTEM },
                            research: entry(nil, cost: 0.5, content: "#{BRIEF}\n<research_summary>s</research_summary>",
                                                 'system_prompt_sha' => SHA,
                                                 'messages' => [{ 'type' => 'message', 'role' => 'user', 'content' => 'Research this.' }]))
    record['stages']['forecast'] = { 'openai' => v2_entry(0.3, repairs: forecast_repairs), 'gemini' => v2_entry(0.5) }
    record['stages']['revision'] = { 'openai' => v2_entry(0.35), 'gemini' => v2_entry(0.45) }
    record['stages']['consensus'] = v2_entry(0.4, sha: consensus_sha, user: "Combine #{prompt_version}.")
    record
  end

  def test_stage_prompt_and_system_prompts
    put_run(v2_run)
    _, post = build
    latest = post.call(1)['latest']
    prompt = latest.dig('stages', 'forecast', 'openai', 'prompt')
    assert_equal SHA, prompt['system_prompt_sha']
    assert_equal({ SHA => SYSTEM }, latest['system_prompts'])
    assert_equal({ 'model' => 'm/x', 'temperature' => 0.2 }, prompt['request'])
    message = prompt['messages'].first
    assert_equal 'user', message['role']
    assert message['research_elided']
    assert_equal "Question.\n<research>\n#{SiteBuilder::RESEARCH_MARKER}\n</research>\nForecast.", message['content']
    research_prompt = latest.dig('research', 'prompt')
    assert_equal [{ 'role' => 'user', 'content' => 'Research this.' }], research_prompt['messages']
  end

  def test_research_not_elided_unless_verbatim
    record = v2_run
    record['stages']['forecast']['openai'] = v2_entry(0.3, user: "<research>\nolder brief #{'x' * 300}\n</research>")
    put_run(record)
    _, post = build
    message = post.call(1).dig('latest', 'stages', 'forecast', 'openai', 'prompt', 'messages', 0)
    refute message.key?('research_elided')
    assert_includes message['content'], 'older brief'
  end

  def test_unknown_system_prompt_sha_keeps_the_sha
    put_run(v2_run(consensus_sha: 'f' * 64))
    _, post = build
    latest = post.call(1)['latest']
    assert_equal 'f' * 64, latest.dig('stages', 'consensus', 'prompt', 'system_prompt_sha')
    refute latest['system_prompts'].key?('f' * 64)
  end

  def test_v1_record_has_no_prompt_or_repairs
    put_run(binary_run)
    rows, post = build
    revision = post.call(1).dig('latest', 'stages', 'revision', 'openai')
    assert_nil revision['prompt']
    assert_nil revision['repairs']
    assert_empty post.call(1).dig('latest', 'system_prompts')
    assert_nil rows.first['repairs']
    assert_empty post.call(1)['prompt_texts']
  end

  def test_repairs_per_stage_and_in_index
    repair = { 'kind' => 'probability_clamped', 'detail' => { 'from' => 1.0, 'to' => 0.999 } }
    put_run(v2_run(forecast_repairs: [repair]))
    rows, post = build
    assert_equal [repair], post.call(1).dig('latest', 'stages', 'forecast', 'openai', 'repairs')
    assert_equal [], post.call(1).dig('latest', 'stages', 'forecast', 'gemini', 'repairs')
    repairs = rows.first['repairs']
    assert_equal ['probability_clamped'], repairs['forecast:openai']
    assert_equal [], repairs['consensus']
    assert_equal 5, repairs.length
  end

  def test_prompt_texts_for_diffing_runs_with_different_prompt_versions
    put_run(v2_run('2026-11-01T00:00:00Z', prompt_version: 'v1'))
    put_run(v2_run('2026-11-02T00:00:00Z', prompt_version: 'v2'))
    _, post = build
    data = post.call(1)
    first, second = data['runs'].map { |r| r['prompts'] }
    assert_equal %w[research forecast:openai forecast:gemini revision:openai revision:gemini consensus], first.keys
    assert_equal first['forecast:openai'], second['forecast:openai'], 'identical prompts share a key'
    refute_equal first['consensus'], second['consensus']
    text = data['prompt_texts'][second['consensus']]
    assert_includes text, "=== system ===\n#{SYSTEM}"
    assert_includes text, "=== user ===\nCombine v2."
    assert_includes data['prompt_texts'][first['forecast:openai']], SiteBuilder::RESEARCH_MARKER
  end

  def test_no_prompt_texts_under_one_prompt_version
    put_run(v2_run('2026-11-01T00:00:00Z'))
    put_run(v2_run('2026-11-02T00:00:00Z'))
    _, post = build
    data = post.call(1)
    assert_empty data['prompt_texts']
    assert_equal 6, data['runs'].last['prompts'].length
  end

  def test_rebuild_removes_stale_post_data
    put_run(binary_run)
    build
    stale = File.join(@out, 'data', 'posts', '99.json')
    File.write(stale, '{}')
    build
    refute File.exist?(stale)
  end
end
