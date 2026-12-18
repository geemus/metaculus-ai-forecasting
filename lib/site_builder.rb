# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'time'

require_relative 'asknews'
require_relative 'metaculus'
require_relative 'resolution_record'
require_relative 'run_store'
require_relative 'run_store_reader'
require_relative 'scoring'

# Builds the static analysis site (site.rb) from a run store: copies the
# single-page app in site/ to the output directory and writes the JSON it
# reads:
#
#   data/index.json          one compact row per post, for the list and the
#                            across-question views
#   data/posts/{post_id}.json  the latest submitted run in full (stage
#                            reasoning and prompts, news, research), plus
#                            every run's summary and the resolution
#
# The data is loaded with fetch(), so the output must be served over HTTP
# (`rake site`, or site.rb --serve); full reasoning for every post is too large
# to inline into one page.
#
# Values are normalized per type so the front end needs no parsing: a
# probability (binary), an option => probability map (multiple choice), or a
# percentile => value map with string keys (numeric, discrete).
module SiteBuilder
  APP_DIR = File.expand_path('../site', __dir__)
  APP_FILES = %w[index.html app.js app.css].freeze
  DEFAULT_OUT = './tmp/site'
  PERCENTILES = [5, 10, 20, 30, 40, 50, 60, 70, 80, 90, 95].freeze
  # Stands in for the research brief where a user message quotes it verbatim;
  # the page links it to the Research stage, which holds the text once.
  RESEARCH_MARKER = '[[research brief: see the Research stage]]'
  # Shorter text isn't worth eliding and could match by accident.
  MIN_ELIDED_RESEARCH = 200

  module_function

  # Writes the site to out and returns the index (rows under 'posts', and
  # 'counts' of what was read and left out, so an empty site can say why).
  def build(store: RunStore.new, out: DEFAULT_OUT, include_tests: false, built_at: Time.now)
    # Load test posts too: the index counts them even when they're left out.
    reader = RunStoreReader.new(store: store, include_tests: true)
    runs = reader.runs_by_post
    resolutions = reader.resolutions
    tests, kept = runs.partition { |_, records| records.any? { |r| r['test_question'] } }
    kept += tests if include_tests
    posts = kept.map { |post_id, records| post(post_id.to_s, records, resolutions[post_id]) }
    rows = posts.map { |p| p['summary'] }.sort_by { |r| r['latest_recorded_at'].to_s }.reverse

    FileUtils.rm_rf(File.join(out, 'data'))
    FileUtils.mkdir_p(File.join(out, 'data', 'posts'))
    APP_FILES.each { |file| FileUtils.cp(File.join(APP_DIR, file), File.join(out, file)) }
    index = {
      'built_at' => built_at.utc.iso8601,
      'store' => File.expand_path(store.root),
      'include_tests' => include_tests,
      'counts' => {
        'run_records' => runs.values.sum(&:length),
        'resolution_records' => resolutions.length,
        'test_posts' => tests.length,
        'test_posts_excluded' => include_tests ? 0 : tests.length
      },
      'posts' => rows
    }
    write_json(File.join(out, 'data', 'index.json'), index)
    posts.each { |p| write_json(File.join(out, 'data', 'posts', "#{p['summary']['post_id']}.json"), p) }
    index
  end

  # Detail page data for one post: its latest submitted run in full (nil if
  # every run failed), every run's summary, the resolution, and the index row.
  def post(post_id, records, resolution)
    records = records.sort_by { |r| r['recorded_at'].to_s }
    latest = records.select { |r| r['status'] == 'submitted' }.last
    question = latest && Metaculus::Question.new(data: latest['question'] || {})
    detail = latest && run_detail(latest, question)
    resolution_entry = resolution && resolution_detail(resolution, question)
    prompt_texts = {}
    runs = records.map { |r| run_summary(r, question, prompt_texts) }
    {
      'summary' => summary(post_id, records, latest, detail, resolution_entry),
      'latest' => detail,
      'runs' => runs,
      'prompt_texts' => prompt_diffable?(runs) ? prompt_texts : {},
      'resolution' => resolution_entry
    }
  end

  def summary(post_id, records, latest, detail, resolution)
    last = records.last
    {
      'post_id' => post_id.match?(/\A\d+\z/) ? post_id.to_i : post_id,
      'title' => (latest || last)['title'] || resolution&.fetch('title', nil),
      'type' => (latest || last)['type'] || resolution&.fetch('type', nil),
      'test_question' => records.any? { |r| r['test_question'] },
      'tournaments' => resolution&.fetch('tournaments', nil).then { |t| t.nil? || t.empty? ? tournaments(latest) : t },
      'runs' => records.length,
      'failed_runs' => records.count { |r| r['status'] == 'failed' },
      'latest_status' => last['status'],
      'latest_recorded_at' => last['recorded_at'],
      'submitted_at' => latest&.fetch('recorded_at', nil),
      'prompt_version' => latest&.fetch('prompt_version', nil),
      'consensus' => detail&.dig('stages', 'consensus', 'value'),
      'submitted' => latest && submitted_value(latest),
      'baseline' => detail&.dig('baseline', 'value'),
      'community' => detail&.dig('community', 'value'),
      'cost' => detail&.fetch('cost', nil),
      'repairs' => latest && repairs_by_stage(latest),
      'resolution_status' => resolution&.fetch('status', nil),
      'resolution_label' => resolution&.fetch('label', nil),
      'outcome' => resolution&.fetch('outcome', nil),
      'spot_peer_score' => resolution&.dig('score_data', 'spot_peer_score'),
      'spot_baseline_score' => resolution&.dig('score_data', 'spot_baseline_score')
    }
  end

  # The value that was submitted: the pool from run record schema 3, else the
  # consensus (stages.<submitted_from>.value).
  def submitted_value(record)
    record.dig('stages', record['submitted_from'] || 'consensus', 'value')
  end

  # Tournament slugs from the post's projects, for posts not yet resolved.
  def tournaments(record)
    Array(record&.dig('question', 'projects', 'tournament')).filter_map { |t| t['slug'] }
  end

  # {label => [repair kind, ...]} for each stage of the run that recorded
  # repairs ([] when it parsed cleanly), labelled as Scoring.repair_rows does
  # (forecast:openai, revision:gemini, consensus); nil when none did (schema
  # v1 records). Kinds only, so the index stays small.
  def repairs_by_stage(record)
    rows = Scoring.repair_rows(record)
    rows.empty? ? nil : rows.to_h { |_, label, repairs| [label, repairs.map { |r| r['kind'] }] }
  end

  def run_summary(record, question, prompt_texts = {})
    consensus = record.dig('stages', 'consensus')
    {
      'key' => record['key'],
      'recorded_at' => record['recorded_at'],
      'status' => record['status'],
      'run' => record['run'],
      'prompt_version' => record['prompt_version'],
      'consensus' => consensus && consensus['value'],
      'cost' => record['stages'] && run_cost(record),
      'failed_stages' => record['failed_stages'],
      'error' => record['error'],
      'question_type' => question&.type,
      'prompts' => run_prompts(record, prompt_texts)
    }
  end

  # Each stage's whole prompt as one plain text, for diffing between runs:
  # {label => key} on the run, the texts once per post under prompt_texts
  # (identical prompts across runs share a key). Stages without a recorded
  # prompt are left out.
  def run_prompts(record, prompt_texts)
    return {} unless record['status'] == 'submitted'

    brief = research_brief(record['research'])
    system_prompts = record['system_prompts'] || {}
    stage_entries(record).each_with_object({}) do |(label, raw), out|
      prompt = prompt_detail(raw, label == 'research' ? nil : brief)
      next unless prompt

      text = prompt_text(prompt, system_prompts)
      key = Digest::SHA256.hexdigest(text)[0, 16]
      prompt_texts[key] = text
      out[label] = key
    end
  end

  # [[label, raw response], ...] for research and every stage of a run.
  def stage_entries(record)
    stages = record['stages'] || {}
    entries = [['research', record['research']]]
    %w[forecast revision].each do |stage|
      (stages[stage] || {}).each { |provider, raw| entries << ["#{stage}:#{provider}", raw] }
    end
    entries << ['consensus', stages['consensus']]
    entries.select { |_, raw| raw.is_a?(Hash) }
  end

  def prompt_text(prompt, system_prompts)
    sha = prompt['system_prompt_sha']
    system = system_prompts[sha] || (sha ? "(system prompt #{sha} not in the record)" : '(no system prompt recorded)')
    parts = ["=== system ===\n#{system}"]
    prompt['messages'].each { |m| parts << "=== #{m['role']} ===\n#{m['content']}" }
    parts << "=== request ===\n#{JSON.pretty_generate(prompt['request'])}" if prompt['request']
    parts.join("\n\n")
  end

  # Diffs are offered only between runs under different prompt versions, so
  # the texts are written only when there are at least two.
  def prompt_diffable?(runs)
    runs.reject { |r| r['prompts'].empty? }.map { |r| r['prompt_version'] }.uniq.length > 1
  end

  def run_detail(record, question)
    q = question.data['question'] || {}
    revisions = record.dig('stages', 'revision') || {}
    forecasts = record.dig('stages', 'forecast') || {}
    brief = research_brief(record['research'])
    entry = ->(raw) { stage_entry(raw, research_brief: brief) }
    stages = {
      'forecast' => forecasts.transform_values(&entry),
      'revision' => revisions.transform_values(&entry),
      'consensus' => record.dig('stages', 'consensus')&.then(&entry)
    }
    research = record['research'] && stage_entry(record['research'])
    {
      'recorded_at' => record['recorded_at'],
      'key' => record['key'],
      'run' => record['run'],
      'prompt_version' => record['prompt_version'],
      'prompt_versions' => record['prompt_versions'],
      'question' => question_detail(question.data, q),
      'news' => news_detail(record['news']),
      'research' => research,
      'stages' => stages,
      'system_prompts' => used_system_prompts(record['system_prompts'], [research, *stages['forecast'].values,
                                                                         *stages['revision'].values, stages['consensus']]),
      'baseline' => baseline(question, revisions, record['mechanical_baseline']),
      'community' => community(question, q),
      'submission' => record['submission'],
      'submitted_from' => record['submitted_from'] || 'consensus',
      'cost' => run_cost(record)
    }
  end

  def question_detail(post, q)
    {
      'url' => "https://www.metaculus.com/questions/#{post['id']}/",
      'description' => q['description'],
      'resolution_criteria' => q['resolution_criteria'],
      'fine_print' => q['fine_print'],
      'options' => q['options'],
      'unit' => q['unit'],
      'scaling' => q['scaling']&.except('continuous_range'),
      'scheduled_close_time' => q['scheduled_close_time'],
      'scheduled_resolve_time' => q['scheduled_resolve_time']
    }
  end

  def news_detail(news)
    return nil unless news

    items = news['items'] ? AskNews.blocks(news['items']) : {}
    {
      'summary' => news['summary'],
      'articles' => items.flat_map do |block, articles|
        articles.map do |a|
          { 'block' => block, 'title' => a['eng_title'], 'url' => a['article_url'], 'source' => a['source_id'],
            'pub_date' => a['pub_date'], 'summary' => a['summary'] }
        end
      end
    }
  end

  # The record's system prompt texts the page's stage entries refer to.
  def used_system_prompts(system_prompts, entries)
    shas = entries.filter_map { |e| e&.dig('prompt', 'system_prompt_sha') }
    (system_prompts || {}).slice(*shas)
  end

  # The research brief as forecasts, revisions and consensus quote it, or nil
  # when there is none worth eliding. Mirrors load_research(strip_tags:
  # 'research_summary') in lib/utility.rb: the choices' content joined, with
  # research_summary blocks removed and the result stripped.
  def research_brief(research)
    return nil unless research.is_a?(Hash)

    content = Array(research['choices']).map { |c| c.dig('message', 'content').to_s }.join("\n")
    brief = content.gsub(%r{<research_summary>([\s\S]*?)</research_summary>}, '').strip
    brief.length >= MIN_ELIDED_RESEARCH ? brief : nil
  end

  # The request behind a response (run record schema 2): the system prompt's
  # sha (its text is in the record's system_prompts), the other messages as
  # plain text, and the request parameters. A research brief quoted verbatim
  # in a message is replaced by RESEARCH_MARKER. Nil when not recorded
  # (schema 1, or a stage cached before requests were recorded); the page
  # never re-renders one.
  def prompt_detail(raw, research_brief = nil)
    return nil unless raw['system_prompt_sha'] || raw['messages']

    messages = Array(raw['messages']).map do |m|
      content = message_text(m['content'])
      elided = research_brief && content.include?(research_brief)
      { 'role' => m['role'], 'content' => elided ? content.gsub(research_brief, RESEARCH_MARKER) : content,
        'research_elided' => elided || nil }.compact
    end
    { 'system_prompt_sha' => raw['system_prompt_sha'], 'messages' => messages, 'request' => raw['request'] }
  end

  # Message content as text: a string, or the text of content parts.
  def message_text(content)
    case content
    when String then content
    when Array then content.map { |part| part.is_a?(Hash) ? part['text'] || JSON.generate(part) : part.to_s }.join("\n")
    when nil then ''
    else JSON.generate(content)
    end
  end

  # What the page shows for one raw LLM response. repairs is nil when not
  # recorded (schema 1), [] when the output parsed cleanly.
  def stage_entry(raw, research_brief: nil)
    message = raw.dig('choices', 0, 'message') || {}
    usage = raw['usage'] || {}
    {
      'model' => raw['model'],
      'host' => raw['provider'],
      'prompt_version' => raw['prompt_version'],
      'cost' => usage['cost'],
      'prompt_tokens' => usage['prompt_tokens'],
      'completion_tokens' => usage['completion_tokens'],
      'content' => Array(raw['choices']).map { |c| c.dig('message', 'content') }.compact.join("\n"),
      'reasoning' => message['reasoning'],
      'value' => raw['value'],
      'repairs' => raw['repairs'],
      'prompt' => prompt_detail(raw, research_brief)
    }
  end

  # Total billed cost of a run's stages (research is cached across runs, so
  # it is counted where it is recorded, on every run that used it).
  def run_cost(record)
    stages = record['stages'] || {}
    entries = [record['research'], stages['consensus'], *(stages['forecast'] || {}).values,
               *(stages['revision'] || {}).values].compact
    entries.sum { |e| e.dig('usage', 'cost') || 0 }.round(6)
  end

  # The mechanical pool of the revised forecasts (Scoring.pooled_value, the
  # same pool the retro scores), in the record's value shape.
  def baseline(question, revisions, text)
    value = Scoring.pooled_value(question, revisions, text)
    warn "WARNING: failed to pool baseline for #{question.data['id']}" if value.nil? && revisions.any?
    { 'value' => value, 'text' => text }
  end

  # The community aggregate at forecast time, as a normalized value, or nil
  # when Metaculus hid it (the usual case on bot tournaments).
  def community(question, q)
    method, latest = ResolutionRecord.community_aggregate(q)
    values = latest && latest['forecast_values']
    return nil unless values

    { 'method' => method, 'forecaster_count' => latest['forecaster_count'],
      'value' => forecast_value(question, values) }
  rescue StandardError
    nil
  end

  # A Metaculus forecast_values array as a normalized value.
  def forecast_value(question, values)
    case question.type
    when 'binary' then values[1]
    when 'multiple_choice' then (question.options || []).zip(values).to_h
    when 'numeric', 'discrete'
      return nil unless question.data.dig('question', 'scaling', 'continuous_range')

      PERCENTILES.to_h { |p| [p.to_s, question.cdf_quantile(values, p / 100.0)] }
    end
  end

  def resolution_detail(record, question)
    question ||= Metaculus::Question.new(data: { 'question' => { 'type' => record['type'],
                                                                 'options' => record['options'],
                                                                 'scaling' => record['scaling'] } })
    {
      'title' => record['title'],
      'type' => record['type'],
      'tournaments' => record['tournaments'],
      'status' => record['status'],
      'raw' => record['resolution'],
      'label' => record['resolution_label'],
      'outcome' => outcome(record),
      'actual_resolve_time' => record['actual_resolve_time'],
      'fetched_at' => record['fetched_at'],
      'score_data' => record['score_data'],
      'my_forecast' => record.dig('my_forecast', 'forecast_values')&.then { |v| forecast_value(question, v) }
    }
  rescue StandardError => e
    warn "WARNING: failed to read resolution for #{record['post_id']}: #{e.class}: #{e.message}"
    nil
  end

  # The outcome in the same terms as a forecast value: 1/0 (binary), the
  # option label (multiple choice), or a number (numeric, discrete; nil when
  # it resolved out of bounds). Nil unless resolved.
  def outcome(record)
    return nil unless record['status'] == 'resolved'

    raw = record['resolution']
    case record['type']
    when 'binary' then { 'yes' => 1, '1' => 1, 'no' => 0, '0' => 0 }[raw.to_s.downcase]
    when 'multiple_choice' then record['resolution_label'] || raw
    when 'numeric', 'discrete' then Float(raw, exception: false)
    end
  end

  def write_json(path, data)
    File.write(path, JSON.generate(data))
  end
end
