# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../lib/stage_scores'

class TestStageScores < Minitest::Test
  COMMENT = <<~COMMENT
    ## Forecaster Positions
    <forecaster provider="openai" model="openai/gpt-sol" host="OpenAI" value="80.0%" pre_revision="90.0%" confidence="75%">
    Argument &quot;quoted&quot;
    </forecaster>
    <forecaster provider="gemini" value="60.0%" pre_revision="N/A" confidence="70%">
    Other argument
    </forecaster>
    <forecaster provider="deepseek" value="70.0%" pre_revision="50.0%" confidence="N/A">
    Third
    </forecaster>
  COMMENT

  def test_parse_forecasters_reads_attributes
    forecasters = StageScores.parse_forecasters(COMMENT)

    assert_equal(%w[openai gemini deepseek], forecasters.map { |f| f[:provider] })
    assert_equal 'openai/gpt-sol', forecasters.first[:model]
    assert_equal '90.0%', forecasters.first[:pre_revision]
    assert_nil forecasters[1][:model]
  end

  def test_parse_forecasters_without_pipeline_comment
    assert_empty StageScores.parse_forecasters('Comments unavailable')
    assert_empty StageScores.parse_forecasters(nil)
  end

  def test_comment_status
    assert_equal :forecasters, StageScores.comment_status(COMMENT)
    assert_equal :escaped, StageScores.comment_status('&lt;forecaster provider=&quot;openai&quot;&gt;')
    assert_equal :no_forecasters, StageScores.comment_status('## Consensus only')
    assert_equal :unavailable, StageScores.comment_status('Comments unavailable (comment fetch failed)')
    assert_equal :unavailable, StageScores.comment_status(nil)
  end

  def test_parse_number
    assert_in_delta 42.5, StageScores.parse_number('42.5%')
    assert_in_delta 1200.0, StageScores.parse_number('1.2e3 kt')
    assert_in_delta(-3.0, StageScores.parse_number('-3 points'))
    assert_nil StageScores.parse_number('N/A')
    assert_nil StageScores.parse_number(nil)
  end

  def test_binary_log_score_matches_baseline_scale
    assert_in_delta 0.0, StageScores.binary_log_score(0.5, 1)
    assert_in_delta 100.0, StageScores.binary_log_score(1.0, 1), 0.2
    assert_in_delta StageScores.binary_log_score(0.8, 1), StageScores.binary_log_score(0.2, 0)
    # Clamped to 0.1% so a confident miss is finite.
    assert_in_delta 100 * (1 + Math.log2(0.001)), StageScores.binary_log_score(0.0, 1)
  end

  def test_binary_variants_skip_missing_values
    variants = StageScores.binary_variants(submitted: 0.72, community: 0.65,
                                           forecasters: StageScores.parse_forecasters(COMMENT))

    assert_in_delta 0.72, variants['submitted (consensus)']
    assert_in_delta 0.9, variants['openai blind']
    refute variants.key?('gemini blind')
    assert_in_delta 0.7, variants['pool revised (median)']
    # Blind pool uses only the two forecasters with a pre-revision value.
    assert_in_delta Aggregation.pool_binary([0.9, 0.5], a: 1.0), variants['pool blind (log-odds mean)']
    assert_operator variants['pool revised (log-odds, a=1.5)'], :>, variants['pool revised (log-odds mean)']
  end

  def test_p50_variants
    forecasters = [
      { provider: 'openai', value: '110.0 units', pre_revision: '100.0 units' },
      { provider: 'gemini', value: '130.0 units', pre_revision: 'N/A' }
    ]
    variants = StageScores.p50_variants(submitted_p50: 120.0, community_p50: nil, forecasters: forecasters)

    assert_in_delta 120.0, variants['pool revised (mean P50)']
    refute variants.key?('pool blind (mean P50)')
    refute variants.key?('community')
  end

  def test_continuous_log_score
    xaxis = (0..4).map(&:to_f)
    uniform = [0.0, 0.25, 0.5, 0.75, 1.0]
    peaked = [0.0, 0.1, 0.9, 0.95, 1.0]

    assert_in_delta 0.0, StageScores.continuous_log_score(uniform, xaxis, 1.5)
    assert_operator StageScores.continuous_log_score(peaked, xaxis, 1.5), :>, 0
    assert_operator StageScores.continuous_log_score(peaked, xaxis, 3.5), :<, 0
    open_cdf = [0.05, 0.25, 0.5, 0.75, 0.9]
    assert_in_delta Math.log(0.1 * 4), StageScores.continuous_log_score(open_cdf, xaxis, :above)
    assert_in_delta Math.log(0.05 * 4), StageScores.continuous_log_score(open_cdf, xaxis, :below)
  end

  def test_summarize_pairs_against_reference
    rows = [
      { id: 1, scores: { 'submitted (consensus)' => 10.0, 'a' => 20.0 } },
      { id: 2, scores: { 'submitted (consensus)' => 30.0, 'a' => 25.0 } },
      { id: 3, scores: { 'a' => 90.0 } }
    ]
    a = StageScores.summarize(rows).find { |s| s[:variant] == 'a' }

    assert_equal 3, a[:n]
    assert_in_delta 45.0, a[:mean]
    assert_equal 2, a[:paired_n]
    assert_in_delta 2.5, a[:vs_reference]
    assert_equal [1, 1], [a[:wins], a[:losses]]
  end

  def test_summarize_lower_is_better_flips_sign
    rows = [{ id: 1, scores: { 'submitted (consensus)' => 0.30, 'a' => 0.10 } }]
    a = StageScores.summarize(rows, higher_is_better: false).find { |s| s[:variant] == 'a' }

    assert_in_delta 0.20, a[:vs_reference]
    assert_equal 1, a[:wins]
  end
end
