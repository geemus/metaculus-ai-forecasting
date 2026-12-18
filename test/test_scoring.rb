# frozen_string_literal: true

require_relative 'test_helper'
require_relative 'scoring_fixtures'
require_relative '../lib/scoring'

class TestScoringFormulas < Minitest::Test
  include ScoringFixtures

  def question(post_id, type)
    Metaculus::Question.new(data: question_snapshot(post_id, type))
  end

  def test_binary_spot_score_and_brier
    q = question(1, 'binary')
    assert_in_delta 100 * (1 + Math.log2(0.7)), Scoring.spot_score(q, 0.7, 'yes')
    assert_in_delta 100 * (1 + Math.log2(0.3)), Scoring.spot_score(q, 0.7, 'no')
    assert_in_delta 0.0, Scoring.spot_score(q, 0.5, 'yes')
    assert_in_delta 0.09, Scoring.brier(q, 0.7, 'yes')
    assert_in_delta 0.49, Scoring.brier(q, 0.7, 'no')
  end

  def test_binary_is_clamped_like_metaculus
    q = question(1, 'binary')
    assert_in_delta 0.999, Scoring.normalize(q, 1.0)
    assert_in_delta 100 * (1 + Math.log2(0.001)), Scoring.spot_score(q, Scoring.normalize(q, 1.0), 'no')
  end

  def test_multiple_choice_score_maps_labels_to_options
    q = question(4, 'multiple_choice')
    value = Scoring.normalize(q, { 'blue' => 0.25, 'Red' => 0.25, ' GREEN ' => 0.5 })
    assert_equal [0.25, 0.5, 0.25], value
    assert_in_delta 100 * Math.log(3 * 0.5) / Math.log(3), Scoring.spot_score(q, value, 'Green')
    assert_in_delta 0.0, Scoring.spot_score(q, [1.0 / 3] * 3, 'Red')
    assert_in_delta (0.25**2) + (0.5**2) + (0.25**2), Scoring.brier(q, value, 'Green')
  end

  def test_multiple_choice_with_unknown_label_is_unusable
    assert_nil Scoring.normalize(question(4, 'multiple_choice'), { 'Red' => 0.5, 'Purple' => 0.5 })
  end

  def test_numeric_uniform_cdf_scores_zero_inside_closed_range
    q = question(3, 'discrete') # both bounds closed
    uniform = DISCRETE_RANGE.each_index.map { |i| i / 11.0 }
    assert_in_delta 0.0, Scoring.spot_score(q, uniform, '4'), 1e-9
  end

  def test_numeric_scores_percentiles_through_the_submitted_cdf
    q = question(2, 'numeric')
    cdf = Scoring.normalize(q, numeric_entry(50, 5)['value'])
    assert_equal NUMERIC_RANGE.length, cdf.length
    assert_equal q.continuous_cdf(numeric_entry(50, 5)['value'].transform_keys(&:to_f)), cdf
    near = Scoring.spot_score(q, cdf, '50')
    far = Scoring.spot_score(q, cdf, '90')
    assert_operator near, :>, 50
    assert_operator far, :<, 0
    assert_in_delta 0.5, Scoring.pit(q, cdf, '50'), 0.01
  end

  def test_numeric_open_bound_uses_the_tail_baseline
    q = question(2, 'numeric') # open upper bound
    cdf = Scoring.normalize(q, numeric_entry(50, 5)['value'])
    above = Scoring.spot_score(q, cdf, 'above_upper_bound')
    assert_in_delta 100 * Math.log((1 - cdf.last) / Scoring::OPEN_BOUND_BASELINE) / 2, above
    assert_in_delta 1.0, Scoring.pit(q, cdf, 'above_upper_bound')
  end

  def test_unplaceable_outcome_is_nil
    assert_nil Scoring.spot_score(question(4, 'multiple_choice'), [0.5, 0.25, 0.25], 'Purple')
    assert_nil Scoring.spot_score(question(1, 'binary'), 0.5, 'annulled')
    assert_nil Scoring.brier(question(2, 'numeric'), [0.0, 1.0], '5')
  end

  def test_distance_per_type
    assert_in_delta 0.2, Scoring.distance(question(1, 'binary'), 0.3, 0.5)
    assert_in_delta 0.3, Scoring.distance(question(4, 'multiple_choice'), [0.5, 0.3, 0.2], [0.2, 0.6, 0.2])
    assert_in_delta 0.4, Scoring.distance(question(2, 'numeric'), [0.0, 0.5, 1.0], [0.0, 0.1, 1.0])
  end

  def test_pooled_value_matches_aggregation_and_recorded_extremization
    q = question(1, 'binary')
    stage = { 'a' => binary_entry(35), 'b' => binary_entry(55) }
    assert_in_delta Aggregation.pool_binary([0.35, 0.55], a: 1.0), Scoring.pooled_value(q, stage, 'Log-odds mean: 45%')
    assert_in_delta Aggregation.pool_binary([0.35, 0.55], a: 1.5),
                    Scoring.pooled_value(q, stage, 'Log-odds pool (extremization a=1.5): 45%')
  end

  def test_pooled_value_keeps_the_record_shape
    mc = Scoring.pooled_value(question(4, 'multiple_choice'), mc_run['stages']['forecast'], nil)
    assert_equal %w[Red Green Blue], mc.keys, 'option order, even when a forecaster lowercased labels'
    assert_in_delta 1.0, mc.values.sum
    numeric = Scoring.pooled_value(question(2, 'numeric'), numeric_run['stages']['revision'], nil)
    assert_in_delta 50.0, numeric['50']
    assert_nil Scoring.pooled_value(question(1, 'binary'), {}, nil)
  end
end

class TestScoringQuestions < Minitest::Test
  include ScoringFixtures

  # From schema 3 the pool is submitted: `submitted` scores it, `consensus`
  # scores the unsubmitted LLM output, and `pool` reads the recorded pool.
  def test_pool_submission_scores_consensus_from_its_own_output
    run = binary_run.merge('submitted_from' => 'pool')
    run['stages'] = run['stages'].merge('pool' => { 'value' => 0.5 })
    run['submission'] = { 'forecast' => [{ 'probability_yes' => 0.5 }] }
    s = Scoring.question_scores(run, resolution(1, 'binary', 'yes'))
    assert_in_delta 100 * (1 + Math.log2(0.5)), s['stages']['submitted']['score']
    assert_in_delta 100 * (1 + Math.log2(0.5)), s['stages']['pool']['score']
    assert_in_delta 100 * (1 + Math.log2(0.40)), s['stages']['consensus']['score']
    assert_equal 'pool', s['submitted_from']
  end

  def test_pool_submission_without_a_consensus_still_scores
    run = binary_run.merge('submitted_from' => 'pool')
    run['stages'] = run['stages'].merge('consensus' => nil)
    s = Scoring.question_scores(run, resolution(1, 'binary', 'yes'))
    assert_nil s['stages']['consensus']
    assert s['stages']['submitted']['score']
  end

  def test_binary_question_scores_every_stage
    s = Scoring.question_scores(binary_run, resolution(1, 'binary', 'yes', spot_baseline_score: -25.0))
    stages = s['stages']
    assert_in_delta 100 * (1 + Math.log2(0.42)), stages['submitted']['score'], 1e-9, 'scores the submitted payload'
    assert_in_delta 100 * (1 + Math.log2(0.40)), stages['consensus']['score'], 1e-9, "scores the consensus's own output"
    assert_equal 'consensus', s['submitted_from'], 'records before schema 3 submitted the consensus'
    assert_in_delta 100 * (1 + Math.log2(0.30)), stages['forecast']['openai']['score']
    assert_in_delta 100 * (1 + Math.log2(0.55)), stages['revision']['gemini']['score']
    pool = Aggregation.pool_binary([0.35, 0.55])
    assert_in_delta 100 * (1 + Math.log2(pool)), stages['pool']['score']
    assert_in_delta Aggregation.pool_binary([0.30, 0.60]), stages['pool_original']['p_yes']
    assert_nil stages['community'], 'hidden from the bot'
    assert_in_delta 0.2, s['disagreement']
    assert_in_delta 0.05, s['revision_moves']['openai']
    assert_in_delta(-25.0, s.dig('metaculus', 'spot_baseline_score'))
  end

  def test_consensus_falls_back_to_parsed_value_without_a_submission
    s = Scoring.question_scores(binary_run(submission: nil), resolution(1, 'binary', 'yes'))
    assert_in_delta 0.40, s['stages']['consensus']['p_yes']
  end

  def test_community_is_scored_when_the_snapshot_has_it
    extra = { 'default_aggregation_method' => 'unweighted',
              'aggregations' => { 'unweighted' => { 'latest' => { 'forecast_values' => [0.2, 0.8] } } } }
    s = Scoring.question_scores(binary_run(question_extra: extra), resolution(1, 'binary', 'yes'))
    assert_in_delta 100 * (1 + Math.log2(0.8)), s['stages']['community']['score']
  end

  def test_numeric_question
    s = Scoring.question_scores(numeric_run, resolution(2, 'numeric', '50'))
    assert_in_delta 50.0, s['stages']['consensus']['p50'], 0.5
    assert_in_delta 0.5, s['stages']['consensus']['pit'], 0.02
    assert_operator s['stages']['consensus']['score'], :>, s['stages']['forecast']['openai']['score']
    assert_nil s['stages']['consensus']['brier']
  end

  def test_discrete_question
    s = Scoring.question_scores(discrete_run, resolution(3, 'discrete', '4'))
    assert_operator s['stages']['revision']['openai']['score'], :>, s['stages']['forecast']['openai']['score'],
                    'revision moved toward the outcome'
  end

  def test_multiple_choice_question
    s = Scoring.question_scores(mc_run, resolution(4, 'multiple_choice', 'Green'))
    assert_in_delta 100 * Math.log(3 * 0.45) / Math.log(3), s['stages']['consensus']['score'], 1e-6
    assert_equal %w[Red Green Blue], s['options']
    assert s['stages']['forecast']['gemini'], 'lowercased labels still score'
  end

  def test_unresolved_questions_are_not_scored
    assert_nil Scoring.question_scores(binary_run, resolution(1, 'binary', 'annulled', status: 'annulled'))
    assert_nil Scoring.question_scores(binary_run, resolution(1, 'binary', 'ambiguous', status: 'ambiguous'))
    assert_nil Scoring.question_scores(binary_run, nil)
  end
end

class TestScoringSummary < Minitest::Test
  include ScoringFixtures

  def scores
    [
      Scoring.question_scores(binary_run(1), resolution(1, 'binary', 'yes', spot_baseline_score: -25.15)),
      Scoring.question_scores(binary_run(5), resolution(5, 'binary', 'no')),
      Scoring.question_scores(numeric_run, resolution(2, 'numeric', '50')),
      Scoring.question_scores(discrete_run, resolution(3, 'discrete', '4')),
      Scoring.question_scores(mc_run, resolution(4, 'multiple_choice', 'Green')),
      nil
    ]
  end

  def test_summary_counts_and_stage_means
    summary = Scoring.summary(scores)
    assert_equal 5, summary['n']
    assert_equal({ 'binary' => 2, 'numeric' => 1, 'discrete' => 1, 'multiple_choice' => 1 }, summary['by_type'])
    assert_equal 5, summary['stages']['consensus']['n']
    assert_equal 2, summary['stages']['consensus']['by_type']['binary']['n']
    refute summary['stages'].key?('community')
  end

  def test_paired_comparisons
    comparisons = Scoring.summary(scores)['comparisons']
    assert_equal 5, comparisons['consensus vs pool']['n']
    assert_equal 0, comparisons['consensus vs community']['n']
    revision = comparisons['revision:openai vs forecast:openai']
    assert_equal 5, revision['n']
    assert_equal revision['n'], revision['wins'] + revision['losses'] + scores.compact.count { |s|
      s['stages']['revision']['openai']['score'] == s['stages']['forecast']['openai']['score']
    }
  end

  def test_calibration_bins_binary_and_multiple_choice_events
    bins = Scoring.summary(scores)['calibration']
    assert_equal(2 + 3, bins.sum { |b| b['n'] })
    forty = bins.find { |b| b['bin'] == '40-50%' }
    assert_equal 4, forty['n'], 'two binary forecasts at 42%, plus Green at 45% and Red at 40%'
    assert_in_delta 0.5, forty['observed'] # one binary resolved yes, and Green won
  end

  def test_pit_and_disagreement
    summary = Scoring.summary(scores)
    assert_equal 2, summary['pit']['n']
    assert_equal 2, summary['disagreement']['binary']['n']
    assert_equal 1, summary['disagreement']['numeric']['n']
  end

  def test_metaculus_check
    check = Scoring.summary(scores)['metaculus_check']
    assert_equal 1, check['n']
    assert_in_delta 0.0, check['mean_abs_diff'], 0.01
  end

  def test_report_renders
    report = Scoring.report(Scoring.summary(scores))
    assert_match(/Scored 5 resolved questions/, report)
    assert_match(/consensus vs pool \| 5 \|/, report)
    assert_match(/community: not available/, report)
    assert_match(/Check against Metaculus/, report)
  end

  def test_empty_summary
    summary = Scoring.summary([])
    assert_equal 0, summary['n']
    assert_match(/Scored 0/, Scoring.report(summary))
  end
end

class TestScoringExcerptSelection < Minitest::Test
  def score(post_id, consensus, revision: {}, moves: {})
    {
      'post_id' => post_id,
      'stages' => { 'submitted' => { 'score' => consensus },
                    'revision' => revision.transform_values { |v| { 'score' => v } } },
      'revision_moves' => moves
    }
  end

  def test_rules_and_order
    scores = [
      score(1, -80), score(2, 10, revision: { 'openai' => 50 }), score(3, 40, moves: { 'gemini' => 0.3 }),
      score(4, 60), score(5, -10, revision: { 'openai' => 0 })
    ]
    picked = Scoring.select_for_excerpts(scores, worst: 1)
    assert_equal [1, 2, 3], picked.keys
    assert_match(/among the 1 lowest submitted scores \(-80\)/, picked[1].first)
    assert_match(/submitted forecast overrode openai \(it scored 40 higher\)/, picked[2].first)
    assert_match(/gemini moved 0.30/, picked[3].first)
  end

  def test_limit_and_reasons_accumulate
    scores = [score(1, -80, revision: { 'openai' => 0 }, moves: { 'openai' => 0.5 }), score(2, -70), score(3, -60)]
    picked = Scoring.select_for_excerpts(scores, worst: 3, limit: 2)
    assert_equal [1, 2], picked.keys
    assert_equal 3, picked[1].length
  end
end

class TestScoringRepairs < Minitest::Test
  include ScoringFixtures

  def with_repairs(entry, repairs) = entry.merge('repairs' => repairs)

  def runs
    clamp = [{ 'kind' => 'probability_clamped', 'detail' => { 'from' => 1.0, 'to' => 0.999 } }]
    v2 = binary_run(1)
    v2['stages'] = {
      'forecast' => { 'openai' => with_repairs(binary_entry(30), clamp), 'gemini' => with_repairs(binary_entry(60), []) },
      'revision' => { 'openai' => with_repairs(binary_entry(35), []), 'gemini' => with_repairs(binary_entry(55), []) },
      'consensus' => with_repairs(binary_entry(40), [])
    }
    [v2, binary_run(5)] # binary_run(5) is a v1 record: repairs not recorded
  end

  def test_rates_count_only_recorded_entries
    summary = Scoring.repair_summary(runs)
    assert_equal 2, summary['runs']
    assert_equal 1, summary['runs_recorded']
    assert_equal({ 'n' => 1, 'repaired' => 1, 'rate' => 1.0, 'kinds' => { 'probability_clamped' => 1 } },
                 summary['by_label']['forecast:openai'])
    assert_in_delta 0.5, summary['by_stage']['forecast']['rate']
    assert_in_delta 0.0, summary['by_stage']['consensus']['rate']
  end

  def test_scores_repaired_vs_clean
    scores = [Scoring.question_scores(runs.first, resolution(1, 'binary', 'yes'))]
    summary = Scoring.repair_summary(runs, scores)
    assert_equal 1, summary['scores']['repaired']['n']
    assert_equal 4, summary['scores']['clean']['n']
    assert_in_delta scores.first.dig('stages', 'forecast', 'openai', 'score'), summary['scores']['repaired']['mean']
    report = Scoring.repair_report(summary)
    assert_match(/Recorded in 1 of 2 runs/, report)
    assert_match(/forecast:openai \| 1 \| 1 \| 100.0% \| 1 probability_clamped/, report)
    assert_match(/repaired vs clean/, report)
  end

  def test_report_without_recorded_repairs
    assert_match(/Not recorded in any of 1 runs/, Scoring.repair_report(Scoring.repair_summary([binary_run])))
  end
end
