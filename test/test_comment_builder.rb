# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../lib/comment_builder'

class TestCommentBuilder < Minitest::Test
  POST_ID = 'test_comment_builder'

  def setup
    init_cache(POST_ID)
  end

  def teardown
    FileUtils.rm_rf("./tmp/#{POST_ID}")
  end

  def response(provider, pct, model: nil, host: nil)
    body = { 'choices' => [{ 'message' => { 'content' => "<probability>\n#{pct}%\n</probability>" } }] }
    body['model'] = model if model
    body['provider'] = host if host
    Response.new(provider, json: body.to_json)
  end

  def binary_question
    Metaculus::Question.new(data: { 'question' => { 'type' => 'binary' } })
  end

  def test_pre_revision_reads_the_original_forecast
    File.write(cache_path(POST_ID, 'forecasts/forecast.openai.json'), response(:openai, 28).data.to_json)
    out = CommentBuilder.build_forecaster_positions(POST_ID, binary_question, [response(:openai, 23)])
    assert_includes out, 'value="23.0%" pre_revision="28.0%"'
  end

  # A missing original must not masquerade as "no Delphi movement".
  def test_pre_revision_is_na_when_original_missing
    out = nil
    _, err = capture_io do
      out = CommentBuilder.build_forecaster_positions(POST_ID, binary_question, [response(:openai, 23)])
    end
    assert_includes out, 'value="23.0%" pre_revision="N/A"'
    assert_match(/no original forecast for openai/, err)
  end

  def test_records_resolved_model
    out = CommentBuilder.build_forecaster_positions(POST_ID, binary_question,
                                                    [response(:openai, 23, model: 'openai/gpt-6.1-sol')])
    assert_includes out, '<forecaster provider="openai" model="openai/gpt-6.1-sol" value="23.0%"'
  end

  def test_omits_model_when_absent
    out = nil
    capture_io { out = CommentBuilder.build_forecaster_positions(POST_ID, binary_question, [response(:openai, 23)]) }
    refute_includes out, 'model='
    refute_includes out, 'host='
  end

  def test_records_serving_host
    out = CommentBuilder.build_forecaster_positions(POST_ID, binary_question,
                                                    [response(:deepseek, 23, model: 'deepseek/deepseek-v4-pro',
                                                                             host: 'DeepSeek')])
    assert_includes out, '<forecaster provider="deepseek" model="deepseek/deepseek-v4-pro" host="DeepSeek" value="23.0%"'
  end

  # ─── pool submission ─────────────────────────────────────────────────────────

  def test_pool_submission_shows_the_pool_and_marks_the_consensus_unsubmitted
    revisions = [response(:openai, 30), response(:gemini, 60)]
    pool = PooledForecast.new(binary_question, revisions)
    out = nil
    capture_io do
      out = CommentBuilder.build_pipeline_comment(POST_ID, binary_question, response(:deepseek, 70), revisions, submission: pool)
    end
    assert_includes out, '- **Submitted**: mechanical pool of openai, gemini'
    assert_includes out, '## Consensus Analysis (not submitted)'
    assert_includes out, "## Final Forecast\n<probability>\n#{(pool.probability * 100).round(1)}%"
  end

  def test_pool_submission_without_a_consensus
    revisions = [response(:openai, 30), response(:gemini, 60)]
    out = nil
    capture_io do
      out = CommentBuilder.build_pipeline_comment(POST_ID, binary_question, nil, revisions,
                                                  submission: PooledForecast.new(binary_question, revisions))
    end
    assert_includes out, '_Consensus unavailable._'
  end

  def test_consensus_submission_keeps_the_plain_heading
    out = nil
    capture_io { out = CommentBuilder.build_pipeline_comment(POST_ID, binary_question, response(:deepseek, 70), [response(:openai, 30)]) }
    assert_includes out, '- **Submitted**: LLM consensus (no mechanical pool)'
    assert_includes out, "## Consensus Analysis\n"
  end
end
