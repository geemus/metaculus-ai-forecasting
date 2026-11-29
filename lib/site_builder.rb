# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'time'

require_relative 'aggregation'
require_relative 'asknews'
require_relative 'metaculus'
require_relative 'resolution_record'
require_relative 'run_store'

# Builds the static analysis site (site.rb) from a run store: copies the
# single-page app in site/ to the output directory and writes the JSON it
# reads:
#
#   data/index.json          one compact row per post, for the list and the
#                            across-question views
#   data/posts/{post_id}.json  the latest submitted run in full (stage
#                            reasoning, news, research), plus every run's
#                            summary and the resolution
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

  module_function

  # Writes the site to out and returns the index (rows under 'posts', and
  # 'counts' of what was read and left out, so an empty site can say why).
  def build(store: RunStore.new, out: DEFAULT_OUT, include_tests: false, built_at: Time.now)
    runs = load_runs(store)
    resolutions = load_resolutions(store)
    tests, kept = runs.partition { |_, records| records.any? { |r| r['test_question'] } }
    kept += tests if include_tests
    posts = kept.map { |post_id, records| post(post_id, records, resolutions[post_id.to_s]) }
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

  # { post_id => [records oldest first] }. Unreadable files are skipped with
  # a warning, so one bad record doesn't stop the build.
  def load_runs(store)
    store.list('runs/').each_with_object({}) do |key, by_post|
      record = read(store, key) or next
      (by_post[record['post_id'].to_s] ||= []) << record.merge('key' => key)
    end
  end

  def load_resolutions(store)
    store.list('resolutions/').each_with_object({}) do |key, by_post|
      record = read(store, key) or next
      by_post[record['post_id'].to_s] = record
    end
  end

  def read(store, key)
    store.get(key)
  rescue StandardError => e
    warn "WARNING: skipping #{key}: #{e.class}: #{e.message}"
    nil
  end

  # Detail page data for one post: its latest submitted run in full (nil if
  # every run failed), every run's summary, the resolution, and the index row.
  def post(post_id, records, resolution)
    records = records.sort_by { |r| r['recorded_at'].to_s }
    latest = records.select { |r| r['status'] == 'submitted' }.last
    question = latest && Metaculus::Question.new(data: latest['question'] || {})
    detail = latest && run_detail(latest, question)
    resolution_entry = resolution && resolution_detail(resolution, question)
    {
      'summary' => summary(post_id, records, latest, detail, resolution_entry),
      'latest' => detail,
      'runs' => records.map { |r| run_summary(r, question) },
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
      'baseline' => detail&.dig('baseline', 'value'),
      'community' => detail&.dig('community', 'value'),
      'cost' => detail&.fetch('cost', nil),
      'resolution_status' => resolution&.fetch('status', nil),
      'resolution_label' => resolution&.fetch('label', nil),
      'outcome' => resolution&.fetch('outcome', nil),
      'spot_peer_score' => resolution&.dig('score_data', 'spot_peer_score'),
      'spot_baseline_score' => resolution&.dig('score_data', 'spot_baseline_score')
    }
  end

  # Tournament slugs from the post's projects, for posts not yet resolved.
  def tournaments(record)
    Array(record&.dig('question', 'projects', 'tournament')).filter_map { |t| t['slug'] }
  end

  def run_summary(record, question)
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
      'question_type' => question&.type
    }
  end

  def run_detail(record, question)
    q = question.data['question'] || {}
    revisions = record.dig('stages', 'revision') || {}
    forecasts = record.dig('stages', 'forecast') || {}
    {
      'recorded_at' => record['recorded_at'],
      'key' => record['key'],
      'run' => record['run'],
      'prompt_version' => record['prompt_version'],
      'prompt_versions' => record['prompt_versions'],
      'question' => question_detail(question.data, q),
      'news' => news_detail(record['news']),
      'research' => record['research'] && stage_entry(record['research']),
      'stages' => {
        'forecast' => forecasts.transform_values { |e| stage_entry(e) },
        'revision' => revisions.transform_values { |e| stage_entry(e) },
        'consensus' => record.dig('stages', 'consensus')&.then { |e| stage_entry(e) }
      },
      'baseline' => baseline(question.type, revisions.values.map { |e| e['value'] }, record['mechanical_baseline']),
      'community' => community(question, q),
      'submission' => record['submission'],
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

  # What the page shows for one raw LLM response.
  def stage_entry(raw)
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
      'value' => raw['value']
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

  # The mechanical pool of the revised forecasts, recomputed from their parsed
  # values with the extremization factor the run recorded (its text names it
  # when it isn't 1).
  def baseline(type, values, text)
    values = values.compact
    a = text.to_s[/a=([\d.]+)/, 1]&.to_f || 1.0
    value = unless values.empty?
              case type
              when 'binary' then Aggregation.pool_binary(values, a: a)
              when 'multiple_choice' then Aggregation.pool_multiple_choice(values, a: a)
              when 'numeric', 'discrete'
                keys = PERCENTILES.map(&:to_s)
                keys.zip(Aggregation.pool_numeric(values.map { |v| keys.map { |k| v.fetch(k) } })).to_h
              end
            end
    { 'value' => value, 'text' => text }
  rescue StandardError => e
    warn "WARNING: failed to pool baseline: #{e.class}: #{e.message}"
    { 'value' => nil, 'text' => text }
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
