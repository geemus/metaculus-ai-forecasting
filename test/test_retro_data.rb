# frozen_string_literal: true

require_relative 'test_helper'
require_relative 'scoring_fixtures'
require_relative '../lib/run_store_reader'
require_relative '../lib/scoring'
require_relative '../lib/retro_data'

class TestRunStoreReader < Minitest::Test
  include ScoringFixtures

  def setup
    @dir = Dir.mktmpdir
    @store = RunStore.new(root: @dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def put(key, record)
    @store.put(key, record)
  end

  def test_latest_submitted_run_per_post
    put('runs/1/a.json', binary_run(1, recorded_at: '2026-11-01T00:00:00Z', prompt_version: 'old'))
    put('runs/1/b.json', binary_run(1, recorded_at: '2026-11-03T00:00:00Z', prompt_version: 'new'))
    put('runs/1/c.json', binary_run(1, recorded_at: '2026-11-04T00:00:00Z', status: 'failed'))
    reader = RunStoreReader.new(store: @store)
    assert_equal 'new', reader.latest_run(1)['prompt_version']
    assert_equal 3, reader.runs_by_post[1].length, 'history keeps failures'
    assert_equal 'runs/1/a.json', reader.runs_by_post[1].first['key']
  end

  def test_failure_only_posts_have_no_latest_run
    put('runs/1/a.json', binary_run(1, status: 'failed'))
    reader = RunStoreReader.new(store: @store)
    assert_nil reader.latest_run(1)
    assert_equal 1, reader.runs_by_post[1].length
  end

  def test_test_questions_are_excluded_unless_asked
    put('runs/578/a.json', binary_run(578, test_question: true))
    assert_empty RunStoreReader.new(store: @store).latest_runs
    assert RunStoreReader.new(store: @store, include_tests: true).latest_run(578)
  end

  def test_joined_with_tournament_filter
    put('runs/1/a.json', binary_run(1))
    put('runs/2/a.json', numeric_run(2))
    put('runs/3/a.json', discrete_run(3))
    put('resolutions/1.json', resolution(1, 'binary', 'yes', tournaments: %w[minibench]))
    put('resolutions/2.json', resolution(2, 'numeric', '50', tournaments: %w[fall-futureeval-2026]))
    reader = RunStoreReader.new(store: @store)
    assert_equal [1, 2], reader.joined.map { |run, _| run['post_id'] }.sort
    assert_equal([2], reader.joined(tournament: 'fall-futureeval-2026').map { |run, _| run['post_id'] })
  end

  def test_unreadable_records_are_skipped
    put('runs/1/a.json', binary_run(1))
    FileUtils.mkdir_p(File.join(@dir, 'runs', '9'))
    File.write(File.join(@dir, 'runs', '9', 'bad.json'), '{')
    reader = nil
    _, err = capture_io { reader = RunStoreReader.new(store: @store).tap(&:latest_runs) }
    assert_equal [1], reader.latest_runs.keys
    assert_match(%r{skipping runs/9/bad.json}, err)
  end
end

class TestRetroData < Minitest::Test
  include ScoringFixtures

  def scored(run, res)
    Scoring.question_scores(run, res)
  end

  def test_record_tags_use_the_comment_structure_with_scores
    run = binary_run
    tags = RetroData.record_tags(run, scored(run, resolution(1, 'binary', 'yes')))
    assert_includes tags, '<research_summary>Base rate is low.</research_summary>'
    assert_match(%r{<forecaster provider="openai" model="m/x" host="Host" value="35.0%" pre_revision="30.0%" confidence="medium" score="-?\d+" pre_revision_score="-?\d+">}, tags)
    assert_includes tags, 'Because.'
    assert_match(%r{<consensus_analysis>reasoning</consensus_analysis>}, tags)
    assert_match(%r{<final_forecast>40%</final_forecast>}, tags)
    assert_match(%r{<stage_scores consensus="-?\d+" pool="-?\d+" pool_original="-?\d+"/>}, tags)
    assert_includes tags, '<prompt_version research="v1" forecast="v1" revision="v1" consensus="v1">v1</prompt_version>'
  end

  def test_record_tags_without_scores
    tags = RetroData.record_tags(mc_run, nil)
    refute_includes tags, 'stage_scores'
    assert_match(/value="Green: 50.0%"/, tags)
  end

  def test_long_consensus_analysis_is_capped
    run = binary_run
    run['stages']['consensus'] = binary_entry(40, think: 'x' * 5_000)
    tags = RetroData.record_tags(run, nil)
    assert_match(/truncated, 3000 more characters/, tags)
  end

  def test_excerpt_has_research_and_every_stage
    excerpt = RetroData.excerpt(numeric_run, ['among the 5 lowest consensus scores (-50)'])
    assert excerpt.start_with?('<full_reasoning id="2" reasons="among the 5 lowest consensus scores (-50)">')
    assert_includes excerpt, '<research>'
    assert_equal 4, excerpt.scan(/<response stage="(?:forecast|revision)"/).length
    assert_includes excerpt, '<response stage="consensus">'
    assert excerpt.end_with?('</full_reasoning>')
  end

  def test_excerpt_caps_long_responses
    run = binary_run
    run['research'] = response('r' * 9_000)
    excerpt = RetroData.excerpt(run, ['x'])
    assert_match(/truncated, 4000 more characters/, excerpt)
  end
end
