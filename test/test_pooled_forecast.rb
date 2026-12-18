# frozen_string_literal: true

require_relative 'test_helper'

class TestPooledForecast < Minitest::Test
  PERCENTILE_KEYS = ResponseHelpers::EXPECTED_PERCENTILE_KEYS

  def response(provider, content)
    Response.new(provider, json: { 'choices' => [{ 'message' => { 'content' => content } }] }.to_json)
  end

  def binary(provider, pct) = response(provider, "<probability>\n#{pct}%\n</probability>")

  def numeric(provider, median, keys: PERCENTILE_KEYS)
    lines = keys.map { |k| "Percentile #{k}: #{median + k - 50}" }
    response(provider, "<percentiles>\n#{lines.join("\n")}\n</percentiles>")
  end

  def mc(provider, probs)
    response(provider, "<probabilities>\n#{probs.map { |k, v| "#{k}: #{v}%" }.join("\n")}\n</probabilities>")
  end

  def question(type, extra = {})
    Metaculus::Question.new(data: { 'question' => { 'type' => type, 'unit' => 'cases' }.merge(extra) })
  end

  def test_binary_is_the_log_odds_pool
    pool = PooledForecast.new(question('binary'), [binary(:openai, 30), binary(:gemini, 60)])
    assert_in_delta Aggregation.pool_binary([0.3, 0.6]), pool.probability
    assert_equal %w[openai gemini], pool.providers
    assert_equal :pool, pool.provider
  end

  def test_binary_is_kept_inside_metaculus_bounds
    pool = PooledForecast.new(question('binary'), [binary(:openai, 0), binary(:gemini, 0)])
    assert_in_delta PooledForecast::MIN_PROBABILITY, pool.probability
  end

  def test_numeric_averages_each_percentile
    pool = PooledForecast.new(question('numeric'), [numeric(:openai, 100), numeric(:gemini, 200)])
    assert_equal PERCENTILE_KEYS, pool.percentiles.keys
    assert_in_delta 150.0, pool.percentiles[50]
    assert_in_delta 105.0, pool.percentiles[5]
  end

  # A forecast with a missing or unreadable percentile is left out rather
  # than read as 0 (46849: "$136" parsed as 0 pulled the pool's median down).
  def test_incomplete_forecast_is_left_out
    partial = numeric(:deepseek, 0, keys: [5, 50, 95])
    pool = nil
    capture_io { pool = PooledForecast.new(question('numeric'), [numeric(:openai, 100), numeric(:gemini, 200), partial]) }
    assert_in_delta 150.0, pool.percentiles[50]
    assert_equal %w[openai gemini], pool.providers
    assert_match(/missing percentiles/, pool.excluded['deepseek'])
  end

  def test_build_is_nil_below_two_forecasts
    pool = :unset
    _, err = capture_io { pool = PooledForecast.build(question('binary'), [binary(:openai, 30), response(:gemini, 'no tags')]) }
    assert_nil pool
    assert_match(/1 of 2 forecasts parsed/, err)
  end

  def test_multiple_choice_matches_labels_to_options_in_order
    q = question('multiple_choice', 'options' => %w[Red Green Blue])
    pool = PooledForecast.new(q, [mc(:openai, 'Red' => 50, 'Green' => 30, 'Blue' => 20),
                                  mc(:gemini, ' blue ' => 20, 'red' => 50, 'GREEN' => 30)])
    assert_equal %w[Red Green Blue], pool.probabilities.keys
    assert_in_delta 0.5, pool.probabilities['Red']
    assert_in_delta 1.0, pool.probabilities.values.sum
  end

  def test_multiple_choice_floors_each_option
    q = question('multiple_choice', 'options' => %w[A B])
    pool = PooledForecast.new(q, [mc(:openai, 'A' => 100, 'B' => 0), mc(:gemini, 'A' => 100, 'B' => 0)])
    assert_operator pool.probabilities['B'], :>=, PooledForecast::MIN_PROBABILITY * 0.99
    assert_in_delta 1.0, pool.probabilities.values.sum
  end

  # The comment's Final Forecast section reads the content with the same
  # tags a model's answer uses, and the parser reads it back unchanged.
  def test_content_parses_back_to_the_pool
    pool = PooledForecast.new(question('numeric'), [numeric(:openai, 100), numeric(:gemini, 200)])
    assert_includes pool.content, 'Percentile 50: 150.0 cases'
    reparsed = response(:pool, pool.content).percentiles
    assert_equal pool.percentiles, reparsed
  end

  def test_value_has_the_run_record_shape
    pool = PooledForecast.new(question('numeric'), [numeric(:openai, 100), numeric(:gemini, 200)])
    assert_in_delta 150.0, pool.value['50']
  end

  # The baseline shown to the revision and consensus prompts is the same
  # pool that is submitted.
  def test_mechanical_baseline_text_is_the_submitted_pool
    q = question('multiple_choice', 'options' => %w[Red Green])
    forecasts = [mc(:openai, 'Red' => 60, 'Green' => 40), mc(:gemini, 'red' => 60, 'green' => 40)]
    assert_includes mechanical_baseline(q, forecasts), 'Red: 60.0%'
  end
end
