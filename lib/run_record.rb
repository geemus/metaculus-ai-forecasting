# frozen_string_literal: true

require 'digest'
require 'securerandom'
require 'time'

require_relative 'prompt_version'
require_relative 'run_store'

# One self-contained JSON record per submitted forecast: the question as it
# stood at forecast time (including the community aggregate), news, research,
# every stage's raw LLM response, the mechanical baseline, and what was
# submitted. It is written once after a successful submission and never
# edited; resolutions and scores are recorded separately once known.
#
# `submitted_from` says which stage was submitted: 'pool' (the mechanical
# pool of the revisions, stages.pool, from schema 3) or 'consensus' (the LLM
# consensus, which before schema 3 was always submitted). From schema 3 the
# consensus is recorded even when not submitted, and may be absent if it
# failed while the pool went in.
#
# Raw responses are kept whole (content, model, serving host, usage, cost,
# prompt_version, and the request that produced them) so later analysis can
# recompute anything. Each also carries a `value` parsed with the pipeline's
# own parser, plus the `repairs` that parser had to make, so readers in other
# languages need not reimplement it.
#
# System prompt texts are pulled out of the responses into one top-level
# `system_prompts` map ({sha => text}); each response keeps its
# `system_prompt_sha`.
#
# Bump SCHEMA_VERSION on any change a reader would need to handle; readers
# branch on it rather than old records being rewritten.
module RunRecord
  SCHEMA_VERSION = 3

  module_function

  def build(post_id:, question:, consensus:, forecasts:, revisions:, # rubocop:disable Metrics/ParameterLists
            pool: nil, submitted_from: 'consensus', mechanical_baseline: nil, recorded_at: Time.now)
    research = cached_json(post_id, 'research.json')
    stage_versions = prompt_versions(research, forecasts, revisions, consensus)
    system_prompts = {}
    header(post_id, recorded_at, status: 'submitted').merge(
      'question_id' => question.id,
      'title' => question.title,
      'type' => question.type,
      'prompt_version' => PromptVersion.summary(stage_versions),
      'prompt_versions' => stage_versions,
      'question' => question.data,
      'news' => news(post_id),
      'research' => research && extract_system_prompt(research, system_prompts),
      'stages' => {
        'forecast' => stage(question, forecasts, system_prompts),
        'revision' => stage(question, revisions, system_prompts),
        'pool' => pool && { 'value' => pool.value, 'providers' => pool.providers, 'excluded' => pool.excluded },
        'consensus' => consensus && response_entry(question, consensus, system_prompts)
      },
      'submitted_from' => submitted_from,
      'system_prompts' => system_prompts,
      'mechanical_baseline' => mechanical_baseline,
      'submission' => {
        'forecast' => cached_json(post_id, 'consensus/forecast.json'),
        'comment' => cached_json(post_id, 'consensus/comment.json')&.fetch('text', nil)
      }
    )
  end

  # A run that ended without a submission. Kept minimal, since whatever failed
  # may also have kept the question or stage outputs from loading; it lets
  # coverage tell "ran and failed" from "never ran".
  def build_failure(post_id:, failed_stages:, error: nil, question: nil, recorded_at: Time.now)
    record = header(post_id, recorded_at, status: 'failed')
    record['failed_stages'] = Array(failed_stages).map(&:to_s)
    record['error'] = error
    if question
      record['question_id'] = question.id
      record['title'] = question.title
      record['type'] = question.type
    end
    record
  end

  # Build and store a record, returning its key. Never raises: a failure to
  # record must not fail a forecast that has already been submitted.
  def save(store: RunStore.new, recorded_at: Time.now, **)
    put(store, build(recorded_at: recorded_at, **), recorded_at)
  end

  # Build and store a failure record, returning its key. Never raises.
  def save_failure(store: RunStore.new, recorded_at: Time.now, **)
    put(store, build_failure(recorded_at: recorded_at, **), recorded_at)
  end

  def put(store, record, recorded_at)
    key = RunStore.run_key(record['post_id'], recorded_at: recorded_at, run_id: run_id)
    store.put(key, record)
  rescue StandardError => e
    warn "WARNING: failed to save run record: #{e.class}: #{e.message}"
    nil
  end

  def header(post_id, recorded_at, status:)
    {
      'schema_version' => SCHEMA_VERSION,
      'status' => status,
      'post_id' => post_id.to_s.match?(/\A\d+\z/) ? post_id.to_i : post_id.to_s,
      'test_question' => TestQuestions.test_question?(post_id),
      'recorded_at' => recorded_at.utc.iso8601,
      'run' => run_metadata
    }
  end

  # The version each stage actually ran under. Stage outputs are cached per
  # post and reused, so they can predate the code running consensus.
  def prompt_versions(research, forecasts, revisions, consensus)
    research_response = research && Response.new(:open_router, json: research.to_json)
    PromptVersion.by_stage(
      'research' => [research_response],
      'forecast' => forecasts,
      'revision' => revisions,
      'consensus' => [consensus]
    )
  end

  # CI runs are identified by run id and attempt (a re-run of the same
  # workflow run is a new attempt); local runs get a random suffix.
  def run_id
    if ENV['GITHUB_RUN_ID']
      "#{ENV['GITHUB_RUN_ID']}-#{ENV.fetch('GITHUB_RUN_ATTEMPT', '1')}"
    else
      "local-#{SecureRandom.hex(4)}"
    end
  end

  def run_metadata
    {
      'repository' => ENV.fetch('GITHUB_REPOSITORY', nil),
      'run_id' => ENV.fetch('GITHUB_RUN_ID', nil),
      'run_attempt' => ENV.fetch('GITHUB_RUN_ATTEMPT', nil),
      'workflow' => ENV.fetch('GITHUB_WORKFLOW', nil),
      'commit' => ENV.fetch('GITHUB_SHA', nil)
    }.compact
  end

  def stage(question, responses, system_prompts = {})
    responses.to_h { |response| [response.provider.to_s, response_entry(question, response, system_prompts)] }
  end

  def response_entry(question, response, system_prompts = {})
    # Parse a fresh copy, so its repairs are only those of this type's parser.
    fresh = Response.new(response.provider, json: response.data.to_json)
    value = parsed_value(question, fresh)
    extract_system_prompt(response.data, system_prompts).merge('value' => value, 'repairs' => fresh.repairs)
  end

  # The response data without its system prompt text, which moves to
  # system_prompts under its SHA-256. The recorded sha is checked against the
  # text, so the map only ever holds the text that sha names. Responses
  # cached before requests were recorded have neither field.
  def extract_system_prompt(data, system_prompts)
    text = data['system_prompt']
    sha = data['system_prompt_sha']
    system_prompts[sha] = text if text && sha && Digest::SHA256.hexdigest(text) == sha
    data.except('system_prompt')
  end

  # The forecast value in the type's output format, or nil if it can't be
  # parsed (the raw content is still recorded).
  def parsed_value(question, response)
    case question.type
    when 'binary' then response.probability
    when 'numeric', 'discrete' then response.percentiles.transform_keys(&:to_s)
    when 'multiple_choice' then response.probabilities
    end
  rescue StandardError
    nil
  end

  def news(post_id)
    summary_path = cache_path(post_id, 'outputs/news_summary.md')
    {
      'summary' => File.exist?(summary_path) ? File.read(summary_path) : nil,
      'items' => cached_json(post_id, 'news.json')
    }
  end

  def cached_json(post_id, path)
    full_path = cache_path(post_id, path)
    File.exist?(full_path) ? JSON.parse(File.read(full_path)) : nil
  rescue JSON::ParserError
    nil
  end
end
