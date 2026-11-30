# frozen_string_literal: true

# Run records and resolution records shaped like lib/run_record.rb and
# lib/resolution_record.rb write them, for the scoring, reader and retro tests.
module ScoringFixtures
  NUMERIC_RANGE = (0..200).map { |i| i * 0.5 } # 0.0..100.0, 201 points
  DISCRETE_RANGE = (0..11).map { |i| i - 0.5 } # -0.5..10.5: outcomes 0..10
  PERCENTILE_KEYS = %w[5 10 20 30 40 50 60 70 80 90 95].freeze

  module_function

  def response(content, extra = {})
    { 'choices' => [{ 'message' => { 'content' => content } }], 'model' => 'm/x', 'provider' => 'Host' }.merge(extra)
  end

  def binary_entry(pct, think: 'reasoning')
    response("<think>#{think}</think>\n<forecast_summary>Because.</forecast_summary>\n<confidence>medium</confidence>\n" \
             "<probability>\n#{pct}%\n</probability>").merge('value' => pct / 100.0)
  end

  def numeric_entry(median, spread)
    offsets = { '5' => -2.0, '10' => -1.5, '20' => -1.0, '30' => -0.6, '40' => -0.3, '50' => 0.0,
                '60' => 0.3, '70' => 0.6, '80' => 1.0, '90' => 1.5, '95' => 2.0 }
    value = offsets.transform_values { |o| median + (o * spread) }
    lines = value.map { |k, v| "Percentile #{k}: #{v}" }.join("\n")
    response("<percentiles>\n#{lines}\n</percentiles>").merge('value' => value)
  end

  def mc_entry(probs)
    lines = probs.map { |k, v| "#{k}: #{(v * 100).round(1)}%" }.join("\n")
    response("<probabilities>\n#{lines}\n</probabilities>").merge('value' => probs)
  end

  def question_snapshot(post_id, type, extra = {})
    q = { 'id' => post_id + 1000, 'type' => type, 'title' => "Q#{post_id}" }
    case type
    when 'numeric'
      q['scaling'] = { 'range_min' => 0.0, 'range_max' => 100.0, 'zero_point' => nil,
                       'open_lower_bound' => false, 'open_upper_bound' => true, 'continuous_range' => NUMERIC_RANGE }
    when 'discrete'
      q['scaling'] = { 'range_min' => -0.5, 'range_max' => 10.5, 'zero_point' => nil,
                       'open_lower_bound' => false, 'open_upper_bound' => false, 'continuous_range' => DISCRETE_RANGE }
    when 'multiple_choice'
      q['options'] = %w[Red Green Blue]
    end
    { 'id' => post_id, 'title' => "Q#{post_id}", 'question' => q.merge(extra) }
  end

  # A submitted run record. forecasts/revisions: { provider => entry }.
  def run_record(post_id, type, forecasts:, revisions:, consensus:, submission: nil, recorded_at: '2026-11-01T00:00:00Z', # rubocop:disable Metrics/ParameterLists
                 prompt_version: 'v1', question_extra: {}, test_question: false, status: 'submitted')
    {
      'schema_version' => 1,
      'status' => status,
      'post_id' => post_id,
      'test_question' => test_question,
      'recorded_at' => recorded_at,
      'run' => {},
      'title' => "Q#{post_id}",
      'type' => type,
      'prompt_version' => prompt_version,
      'prompt_versions' => { 'research' => prompt_version, 'forecast' => prompt_version,
                             'revision' => prompt_version, 'consensus' => prompt_version },
      'question' => question_snapshot(post_id, type, question_extra),
      'research' => response("<research_summary>Base rate is low.</research_summary>\n#{'Research detail. ' * 40}"),
      'stages' => { 'forecast' => forecasts, 'revision' => revisions, 'consensus' => consensus },
      'mechanical_baseline' => 'Log-odds mean: 40%',
      'submission' => { 'forecast' => submission, 'comment' => 'comment' }
    }
  end

  def resolution(post_id, type, raw, status: 'resolved', tournaments: %w[minibench], spot_baseline_score: nil) # rubocop:disable Metrics/ParameterLists
    {
      'schema_version' => 1, 'post_id' => post_id, 'type' => type, 'status' => status,
      'resolution' => raw, 'tournaments' => tournaments,
      'score_data' => spot_baseline_score && { 'spot_baseline_score' => spot_baseline_score }
    }
  end

  def binary_run(post_id = 1, **)
    run_record(post_id, 'binary',
               forecasts: { 'openai' => binary_entry(30), 'gemini' => binary_entry(60) },
               revisions: { 'openai' => binary_entry(35), 'gemini' => binary_entry(55) },
               consensus: binary_entry(40),
               submission: [{ 'question' => post_id + 1000, 'probability_yes' => 0.42 }], **)
  end

  def numeric_run(post_id = 2, **)
    run_record(post_id, 'numeric',
               forecasts: { 'openai' => numeric_entry(40, 5), 'gemini' => numeric_entry(60, 5) },
               revisions: { 'openai' => numeric_entry(45, 5), 'gemini' => numeric_entry(55, 5) },
               consensus: numeric_entry(50, 5), **)
  end

  def discrete_run(post_id = 3, **)
    run_record(post_id, 'discrete',
               forecasts: { 'openai' => numeric_entry(3, 1) },
               revisions: { 'openai' => numeric_entry(4, 1) },
               consensus: numeric_entry(4, 1), **)
  end

  def mc_run(post_id = 4, **)
    run_record(post_id, 'multiple_choice',
               forecasts: { 'openai' => mc_entry('Red' => 0.6, 'Green' => 0.3, 'Blue' => 0.1),
                            'gemini' => mc_entry('red' => 0.2, 'Green' => 0.5, 'blue' => 0.3) },
               revisions: { 'openai' => mc_entry('Red' => 0.5, 'Green' => 0.4, 'Blue' => 0.1),
                            'gemini' => mc_entry('Red' => 0.3, 'Green' => 0.5, 'Blue' => 0.2) },
               consensus: mc_entry('Red' => 0.4, 'Green' => 0.45, 'Blue' => 0.15), **)
  end
end
