#!/usr/bin/env ruby
# frozen_string_literal: true

# Counterfactual stage scores for a tournament's resolved questions: would a
# single forecaster, a mechanical pool, or the pre-revision forecasts have
# scored better than the submitted consensus? See lib/stage_scores.rb.
#
# Usage: ruby stage_scores.rb <tournament_id>   (e.g. minibench)

require_relative 'lib/script_helpers'
require_relative 'lib/stage_scores'

tournament_id = ARGV[0] || raise('tournament id argument is required')

questions = Metaculus.list_resolved_tournament_questions(tournament_id)
puts "NOTE: doesn't paginate, so will miss questions if there are more than 100"

def print_table(title, summary, score_label:, diff_label: 'vs submitted')
  puts "\n## #{title}\n\n"
  # With nothing to compare against, the diff columns only restate the reference.
  if summary.length <= 1
    puts format('%<v>-36s %<n>4s %<s>10s', v: 'variant', n: 'n', s: score_label)
    summary.each { |row| puts format('%<v>-36s %<n>4d %<s>10.2f', v: row[:variant], n: row[:n], s: row[:mean]) }
    puts '(no other variants to compare; see the data coverage line above)'
    return
  end

  puts format('%<v>-36s %<n>4s %<s>10s   %<d>-14s', v: 'variant', n: 'n', s: score_label, d: diff_label)
  summary.sort_by { |row| -(row[:vs_reference] || -Float::INFINITY) }.each do |row|
    diff = row[:vs_reference] ? format('%<d>+.2f (n=%<n>d)', d: row[:vs_reference], n: row[:paired_n]) : '-'
    record = row[:paired_n].positive? ? format('better on %<w>d, worse on %<l>d', w: row[:wins], l: row[:losses]) : ''
    puts format('%<v>-36s %<n>4d %<s>10.2f   %<d>-14s %<r>s', v: row[:variant], n: row[:n], s: row[:mean], d: diff, r: record)
  end
end

# Same lookup the pipeline uses, including the synced-question fallback.
def aggregation(question)
  question.send(:latest_aggregations)
rescue StandardError
  nil
end

def submitted_values(question)
  question.data.dig('question', 'my_forecasts', 'latest', 'forecast_values')
end

binary_scores = []
binary_briers = []
model_scores = []
version_scores = []
numeric_errors = []
numeric_logs = []
coverage = { submitted: [], community: [] }
mc_scores = []
comment_statuses = []
community_count = 0

questions.each do |q|
  raw = q.data.dig('question', 'resolution').to_s.downcase
  comment = q.my_comment
  forecasters = StageScores.parse_forecasters(comment)
  version = PromptVersion.from_comment(comment)
  community = aggregation(q)
  comment_statuses << StageScores.comment_status(comment)
  community_count += 1 if community
  submitted = submitted_values(q)

  case q.type
  when 'binary'
    outcome = { 'yes' => 1, '1' => 1, '1.0' => 1, 'no' => 0, '0' => 0, '0.0' => 0 }[raw]
    next if outcome.nil?

    community_p = community && (community['forecast_values']&.last || community['centers']&.first)
    variants = StageScores.binary_variants(submitted: submitted&.last, community: community_p, forecasters: forecasters)
    binary_scores << { id: q.post_id, scores: variants.transform_values { |p| StageScores.binary_log_score(p, outcome) } }
    binary_briers << { id: q.post_id, scores: variants.transform_values { |p| StageScores.brier(p, outcome) } }
    version_scores << { id: q.post_id, version: version, scores: binary_scores.last[:scores] }

    forecasters.each do |f|
      p = StageScores.parse_number(f[:value])
      next unless p && f[:model]

      model_scores << { id: q.post_id, scores: { "#{f[:provider]}: #{f[:model]}" => StageScores.binary_log_score(p / 100, outcome) } }
    end
  when 'numeric', 'discrete'
    xaxis = q.data.dig('question', 'scaling', 'continuous_range')
    next unless xaxis && submitted

    resolution = case raw
                 when 'above_upper_bound' then :above
                 when 'below_lower_bound' then :below
                 else Float(raw, exception: false)
                 end
    next if resolution.nil?

    # P50 error as a share of the question's range; out-of-bounds resolutions
    # are measured to the bound they crossed.
    range = (xaxis.last - xaxis.first).abs
    res_value = { above: xaxis.last, below: xaxis.first }.fetch(resolution, resolution)
    community_cdf = community && community['forecast_values']
    variants = StageScores.p50_variants(
      submitted_p50: q.cdf_quantile(submitted, 0.5),
      community_p50: community_cdf && q.cdf_quantile(community_cdf, 0.5),
      forecasters: forecasters
    )
    numeric_errors << { id: q.post_id, scores: variants.transform_values { |v| 100 * (v - res_value).abs / range } }

    logs = { 'submitted (consensus)' => StageScores.continuous_log_score(submitted, xaxis, resolution) }
    logs['community'] = StageScores.continuous_log_score(community_cdf, xaxis, resolution) if community_cdf
    numeric_logs << { id: q.post_id, scores: logs }

    { submitted: submitted, community: community_cdf }.each do |who, cdf|
      next unless cdf

      coverage[who] << { above: 1.0, below: 0.0 }.fetch(resolution) { q.cdf_at(cdf, resolution) }
    end
  when 'multiple_choice'
    options = q.data.dig('question', 'options')
    idx = options&.index(q.data.dig('question', 'resolution').to_s)
    next if idx.nil? || submitted.nil?

    k = options.length
    score = ->(probs) { 100 * (1 + (Math.log([probs[idx], 1e-6].max) / Math.log(k))) }
    scores = { 'submitted (consensus)' => score.call(submitted) }
    community_probs = community && community['forecast_values']
    scores['community'] = score.call(community_probs) if community_probs
    mc_scores << { id: q.post_id, scores: scores }
  end
end

puts "\n# Stage scores: #{tournament_id} (#{questions.length} resolved questions with a bot forecast)"
puts 'Community values are the latest aggregate, not the time-averaged one peer score uses.'

statuses = comment_statuses.tally
puts format(
  'Data coverage: comments with <forecaster> %<f>d/%<n>d (escaped tags %<e>d, no tags %<t>d, unavailable %<u>d); ' \
  'community aggregate %<c>d/%<n>d',
  n: questions.length, f: statuses.fetch(:forecasters, 0), e: statuses.fetch(:escaped, 0),
  t: statuses.fetch(:no_forecasters, 0), u: statuses.fetch(:unavailable, 0), c: community_count
)
if community_count.zero? && statuses.fetch(:unavailable, 0) == questions.length
  # Seen on minibench mid-tournament: the bot's private comments and the
  # community aggregate stay hidden until the tournament itself resolves.
  puts 'No comments or community aggregate on any question: the tournament may not have resolved yet ' \
       '(both stay hidden until it does). Only the submitted forecast can be scored.'
elsif community_count.zero?
  puts 'No community aggregate on any question (hidden until the tournament resolves, or a bot-only tournament).'
end

unless binary_scores.empty?
  print_table("Binary: log score (#{binary_scores.length} questions; baseline scale, higher is better)",
              StageScores.summarize(binary_scores), score_label: 'mean')
  print_table('Binary: Brier (lower is better; diff positive = better than submitted)',
              StageScores.summarize(binary_briers, higher_is_better: false), score_label: 'mean')
  print_table('Binary: revised forecasts by model (log score)', StageScores.summarize(model_scores), score_label: 'mean')

  puts "\n## Binary: submitted vs community by prompt version\n\n"
  puts '(no community aggregate to compare against)' if version_scores.none? { |r| r[:scores].key?('community') }
  version_scores.group_by { |r| r[:version] }.each do |version, rows|
    row = StageScores.summarize(rows, reference: 'community').find { |s| s[:variant] == 'submitted (consensus)' }
    next unless row && row[:vs_reference]

    puts format('%-14<v>s n=%<n>-3d submitted - community: %<d>+.2f (better on %<w>d, worse on %<l>d)',
                v: version, n: row[:paired_n], d: row[:vs_reference], w: row[:wins], l: row[:losses])
  end
end

unless numeric_errors.empty?
  print_table("Numeric/discrete: P50 error, % of range (#{numeric_errors.length} questions; diff positive = better)",
              StageScores.summarize(numeric_errors, higher_is_better: false), score_label: 'mean')
  print_table('Numeric/discrete: log score vs uniform (higher is better)', StageScores.summarize(numeric_logs), score_label: 'mean')

  puts "\n## Numeric/discrete: interval coverage (well calibrated = 80% / 50%)\n\n"
  coverage.each do |who, pits|
    next if pits.empty?

    in80 = pits.count { |p| p.between?(0.1, 0.9) } * 100.0 / pits.length
    in50 = pits.count { |p| p.between?(0.25, 0.75) } * 100.0 / pits.length
    below = pits.count { |p| p < 0.5 } * 100.0 / pits.length
    puts format('%-10<w>s n=%<n>-3d in P10-P90: %<a>5.1f%%   in P25-P75: %<b>5.1f%%   below P50: %<c>5.1f%%',
                w: who, n: pits.length, a: in80, b: in50, c: below)
  end
end

unless mc_scores.empty?
  print_table("Multiple choice: log score (#{mc_scores.length} questions; baseline scale)",
              StageScores.summarize(mc_scores), score_label: 'mean')
end
