# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../lib/run_store'
require_relative '../lib/run_record'

class TestRunStore < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @store = RunStore.new(root: @dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def test_run_key_layout_sorts_by_time
    early = RunStore.run_key(578, recorded_at: Time.utc(2026, 1, 2, 3, 4, 5), run_id: '99-1')
    late = RunStore.run_key(578, recorded_at: Time.utc(2026, 1, 2, 3, 4, 6), run_id: '11-1')
    assert_equal 'runs/578/20260102T030405Z-99-1.json', early
    assert_operator early, :<, late
  end

  def test_put_get_list_round_trip
    @store.put('runs/1/b.json', { 'a' => 1 })
    @store.put('runs/1/a.json', { 'a' => 2 })
    @store.put('runs/2/a.json', { 'a' => 3 })
    assert_equal({ 'a' => 1 }, @store.get('runs/1/b.json'))
    assert_equal %w[runs/1/a.json runs/1/b.json], @store.list('runs/1')
    assert_equal 3, @store.list.size
  end

  def test_records_are_immutable
    @store.put('runs/1/a.json', {})
    assert_raises(ArgumentError) { @store.put('runs/1/a.json', {}) }
  end

  def test_rejects_keys_outside_root
    assert_raises(ArgumentError) { @store.put('../escape.json', {}) }
    assert_raises(ArgumentError) { @store.put('/abs.json', {}) }
  end
end

class TestRunRecord < Minitest::Test
  POST_ID = 'test_run_record'

  def setup
    init_cache(POST_ID)
    @dir = Dir.mktmpdir
    @store = RunStore.new(root: @dir)
  end

  def teardown
    FileUtils.rm_rf("./tmp/#{POST_ID}")
    FileUtils.rm_rf(@dir)
  end

  def response(provider, content, extra = {})
    Response.new(provider, json: { 'choices' => [{ 'message' => { 'content' => content } }] }.merge(extra).to_json)
  end

  def binary(provider, pct, extra = {})
    response(provider, "<probability>\n#{pct}%\n</probability>", extra)
  end

  def binary_question
    Metaculus::Question.new(data: { 'id' => 1, 'question' => { 'id' => 2, 'type' => 'binary', 'title' => 'Will X?' } })
  end

  def build(consensus: binary(:deepseek, 40), **)
    RunRecord.build(post_id: POST_ID, question: binary_question, consensus: consensus,
                    forecasts: [binary(:openai, 30)], revisions: [binary(:openai, 35)], **)
  end

  def test_records_the_pool_and_what_was_submitted
    revisions = [binary(:openai, 30), binary(:gemini, 60)]
    pool = PooledForecast.new(binary_question, revisions)
    record = build(pool: pool, submitted_from: 'pool')
    assert_equal 3, record['schema_version']
    assert_equal 'pool', record['submitted_from']
    assert_in_delta pool.probability, record['stages']['pool']['value']
    assert_equal %w[openai gemini], record['stages']['pool']['providers']
  end

  def test_consensus_may_be_absent_when_the_pool_was_submitted
    record = build(consensus: nil, submitted_from: 'pool')
    assert_nil record['stages']['consensus']
  end

  def test_records_stages_with_parsed_values_and_raw_data
    record = build
    assert_equal RunRecord::SCHEMA_VERSION, record['schema_version']
    assert_equal 'binary', record['type']
    assert_in_delta 0.30, record.dig('stages', 'forecast', 'openai', 'value')
    assert_in_delta 0.35, record.dig('stages', 'revision', 'openai', 'value')
    assert_in_delta 0.40, record.dig('stages', 'consensus', 'value')
    assert record.dig('stages', 'consensus', 'choices'), 'raw response kept'
  end

  def test_keeps_model_host_and_usage_from_raw_response
    forecast = binary(:openai, 30, 'model' => 'openai/gpt-x', 'provider' => 'OpenAI', 'usage' => { 'cost' => 0.1 })
    record = RunRecord.build(post_id: POST_ID, question: binary_question, consensus: binary(:deepseek, 40),
                             forecasts: [forecast], revisions: [])
    entry = record.dig('stages', 'forecast', 'openai')
    assert_equal 'openai/gpt-x', entry['model']
    assert_equal 'OpenAI', entry['provider']
    assert_in_delta 0.1, entry.dig('usage', 'cost')
  end

  def test_unparseable_value_is_nil_not_an_error
    record = RunRecord.build(post_id: POST_ID, question: binary_question, consensus: response(:deepseek, 'no tags'),
                             forecasts: [], revisions: [])
    assert_nil record.dig('stages', 'consensus', 'value')
  end

  def test_numeric_percentile_keys_are_strings
    question = Metaculus::Question.new(data: { 'question' => { 'type' => 'numeric' } })
    lines = ResponseHelpers::EXPECTED_PERCENTILE_KEYS.map { |p| "Percentile #{p}: #{p * 10}" }.join("\n")
    consensus = response(:deepseek, "<percentiles>\n#{lines}\n</percentiles>")
    record = RunRecord.build(post_id: POST_ID, question: question, consensus: consensus, forecasts: [], revisions: [])
    assert_in_delta 500.0, record.dig('stages', 'consensus', 'value', '50')
  end

  def test_news_items_keep_the_search_apart_from_the_articles
    search = { 'query' => 'q', 'categories' => [], 'model' => 'm', 'fallback' => true }
    news = { 'latest' => [{ 'eng_title' => 'A' }], 'archive' => [], 'search' => search }
    File.write(cache_path(POST_ID, 'news.json'), news.to_json)
    items = build.dig('news', 'items')
    assert_equal search, items['search']
    assert_equal [{ 'eng_title' => 'A' }], AskNews.articles(items)
  end

  def test_includes_cached_news_research_and_submission
    File.write(cache_path(POST_ID, 'outputs/news_summary.md'), 'news summary')
    File.write(cache_path(POST_ID, 'research.json'), { 'choices' => [] }.to_json)
    File.write(cache_path(POST_ID, 'consensus/forecast.json'), [{ 'probability_yes' => 0.4 }].to_json)
    File.write(cache_path(POST_ID, 'consensus/comment.json'), { 'text' => 'the comment' }.to_json)
    record = build
    assert_equal 'news summary', record.dig('news', 'summary')
    assert_equal({ 'choices' => [] }, record['research'])
    assert_equal [{ 'probability_yes' => 0.4 }], record.dig('submission', 'forecast')
    assert_equal 'the comment', record.dig('submission', 'comment')
  end

  def test_missing_cached_files_are_nil
    record = build
    assert_nil record.dig('news', 'summary')
    assert_nil record['research']
    assert_nil record.dig('submission', 'forecast')
  end

  def with_request(response, system, user)
    response.record_request!(system: system, messages: [{ role: 'user', content: user }], params: { model: 'm' })
  end

  def test_system_prompts_are_deduped_into_one_map
    research = ResponseHelpers.request_fields(system: 'research sys', messages: [{ role: 'user', content: 'research this' }])
    File.write(cache_path(POST_ID, 'research.json'), { 'choices' => [] }.merge(research).to_json)
    record = RunRecord.build(post_id: POST_ID, question: binary_question,
                             consensus: with_request(binary(:deepseek, 40), 'consensus sys', 'combine'),
                             forecasts: [with_request(binary(:openai, 30), 'forecaster sys', 'forecast')],
                             revisions: [with_request(binary(:openai, 35), 'forecaster sys', 'revise')])
    shas = %w[research consensus forecaster].to_h { |name| [name, Digest::SHA256.hexdigest("#{name} sys")] }
    assert_equal shas.values.sort, record['system_prompts'].keys.sort
    assert_equal 'forecaster sys', record['system_prompts'][shas['forecaster']]
    entry = record.dig('stages', 'revision', 'openai')
    assert_equal shas['forecaster'], entry['system_prompt_sha']
    refute entry.key?('system_prompt'), 'text lives only in system_prompts'
    assert_equal [{ 'role' => 'user', 'content' => 'revise' }], entry['messages']
    assert_equal shas['research'], record.dig('research', 'system_prompt_sha')
    refute record['research'].key?('system_prompt')
    assert_equal 'research this', record.dig('research', 'messages', 0, 'content')
  end

  def test_mismatched_system_prompt_text_is_left_out
    forecast = binary(:openai, 30, 'system_prompt' => 'edited', 'system_prompt_sha' => Digest::SHA256.hexdigest('original'))
    record = RunRecord.build(post_id: POST_ID, question: binary_question, consensus: binary(:deepseek, 40),
                             forecasts: [forecast], revisions: [])
    assert_empty record['system_prompts']
    assert_equal Digest::SHA256.hexdigest('original'), record.dig('stages', 'forecast', 'openai', 'system_prompt_sha')
  end

  def test_responses_cached_before_recording_have_no_request
    entry = build.dig('stages', 'forecast', 'openai')
    refute entry.key?('messages')
    refute entry.key?('system_prompt_sha')
  end

  def test_repairs_recorded_per_stage
    record = RunRecord.build(post_id: POST_ID, question: binary_question,
                             consensus: response(:deepseek, '<probability>45</probability>'),
                             forecasts: [binary(:openai, 30)], revisions: [])
    assert_equal [], record.dig('stages', 'forecast', 'openai', 'repairs')
    assert_equal(['percent_inferred'], record.dig('stages', 'consensus', 'repairs').map { |r| r['kind'] })
  end

  def test_repairs_come_only_from_the_question_types_parser
    consensus = response(:deepseek, "<probability>45</probability>\n<percentiles>\nPercentile 50: 1\n</percentiles>")
    capture_io { consensus.percentiles }
    record = RunRecord.build(post_id: POST_ID, question: binary_question, consensus: consensus, forecasts: [], revisions: [])
    assert_equal(['percent_inferred'], record.dig('stages', 'consensus', 'repairs').map { |r| r['kind'] })
  end

  def test_save_writes_under_post_prefix
    key = RunRecord.save(store: @store, post_id: POST_ID, question: binary_question, consensus: binary(:deepseek, 40),
                         forecasts: [], revisions: [])
    assert_match %r{\Aruns/#{POST_ID}/\d{8}T\d{6}Z-}, key
    assert_equal 'binary', @store.get(key)['type']
  end

  def test_save_never_raises
    broken = Object.new
    def broken.put(*) = raise('disk full')
    key = nil
    _, err = capture_io do
      key = RunRecord.save(store: broken, post_id: POST_ID, question: binary_question,
                           consensus: binary(:deepseek, 40), forecasts: [], revisions: [])
    end
    assert_nil key
    assert_match(/failed to save run record/, err)
  end
end

class TestRunRecordStatusAndVersions < Minitest::Test
  POST_ID = 'test_run_record_status'

  def setup
    init_cache(POST_ID)
    @dir = Dir.mktmpdir
    @store = RunStore.new(root: @dir)
  end

  def teardown
    FileUtils.rm_rf("./tmp/#{POST_ID}")
    FileUtils.rm_rf(@dir)
  end

  def binary(provider, pct, version: nil)
    data = { 'choices' => [{ 'message' => { 'content' => "<probability>\n#{pct}%\n</probability>" } }] }
    data['prompt_version'] = version if version
    Response.new(provider, json: data.to_json)
  end

  def question
    Metaculus::Question.new(data: { 'id' => 1, 'question' => { 'id' => 2, 'type' => 'binary', 'title' => 'Will X?' } })
  end

  def build(forecast_version:, consensus_version:)
    File.write(cache_path(POST_ID, 'research.json'), { 'choices' => [], 'prompt_version' => forecast_version }.to_json)
    RunRecord.build(post_id: POST_ID, question: question, consensus: binary(:deepseek, 40, version: consensus_version),
                    forecasts: [binary(:openai, 30, version: forecast_version)],
                    revisions: [binary(:openai, 35, version: consensus_version)])
  end

  def test_submitted_record_has_status
    assert_equal 'submitted', build(forecast_version: 'a', consensus_version: 'a')['status']
  end

  def test_prompt_version_reflects_each_stage_not_current_code
    record = build(forecast_version: 'old', consensus_version: 'new')
    assert_equal({ 'research' => 'old', 'forecast' => 'old', 'revision' => 'new', 'consensus' => 'new' },
                 record['prompt_versions'])
    assert_equal 'mixed', record['prompt_version']
  end

  def test_shared_prompt_version_is_reported
    assert_equal 'same', build(forecast_version: 'same', consensus_version: 'same')['prompt_version']
  end

  def test_failure_record
    record = RunRecord.build_failure(post_id: POST_ID, failed_stages: %w[research], error: 'boom', question: question)
    assert_equal 'failed', record['status']
    assert_equal %w[research], record['failed_stages']
    assert_equal 'boom', record['error']
    assert_equal 'Will X?', record['title']
    assert record['run'], 'run metadata kept'
  end

  def test_failure_record_without_question
    record = RunRecord.build_failure(post_id: POST_ID, failed_stages: [])
    assert_equal 'failed', record['status']
    refute record.key?('title')
  end

  def test_save_failure_writes_under_post_prefix
    key = RunRecord.save_failure(store: @store, post_id: POST_ID, failed_stages: %w[consensus])
    assert_match %r{\Aruns/#{POST_ID}/}, key
    assert_equal 'failed', @store.get(key)['status']
  end
end
