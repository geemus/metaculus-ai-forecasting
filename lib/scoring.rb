# frozen_string_literal: true

require_relative 'aggregation'
require_relative 'metaculus'
require_relative 'resolution_record'

# Deterministic scores for every pipeline stage on resolved questions, from a
# run record (lib/run_record.rb) plus a resolution record
# (lib/resolution_record.rb). Used by the retro, scores.rb and the front end.
#
# Scores are Metaculus spot baseline scores, so they share units with
# score_data.spot_baseline_score: 0 is the uniform baseline, higher is better.
#   binary, multiple choice: 100 * ln(N * p) / ln(N), p the probability on the outcome
#   numeric, discrete:       100 * ln(pmf / baseline) / 2 over the CDF's buckets
# Binary and multiple choice also get a Brier score (lower is better).
#
# Each stage's forecast is scored as if it had been submitted: numeric
# percentiles go through Question#continuous_cdf, the same transform the
# pipeline submits with. `submitted` scores the payload Metaculus received
# (the pool from run record schema 3, the LLM consensus before); `consensus`
# scores the LLM consensus's own output whether or not it was submitted, so
# `consensus vs pool` measures whether its edits to the pool gain score.
module Scoring
  # Metaculus accepts probabilities in [0.001, 0.999].
  MIN_PROBABILITY = 0.001
  # Out-of-bounds bucket baseline for numeric/discrete scores.
  OPEN_BOUND_BASELINE = 0.05
  CALIBRATION_BINS = 10

  module_function

  # ─── Single forecasts ───────────────────────────────────────────────────────

  # Spot baseline score of a normalized forecast (see normalize), or nil when
  # the outcome can't be placed.
  def spot_score(question, value, resolution)
    return nil if value.nil?

    pmf, bucket = pmf_and_bucket(question, value, resolution)
    return nil if bucket.nil?

    mass = [pmf[bucket], 1e-12].max
    if continuous?(question)
      open_bounds = %w[open_lower_bound open_upper_bound].count { |k| question.data.dig('question', 'scaling', k) }
      baseline = if bucket.zero? || bucket == pmf.length - 1
                   OPEN_BOUND_BASELINE
                 else
                   (1 - (OPEN_BOUND_BASELINE * open_bounds)) / (pmf.length - 2)
                 end
      100 * Math.log(mass / baseline) / 2
    else
      100 * Math.log(mass * pmf.length) / Math.log(pmf.length)
    end
  end

  # Brier score (lower is better): (p - outcome)^2 for binary, the sum over
  # options for multiple choice (as Question#error_summary computes them);
  # nil for numeric/discrete.
  def brier(question, value, resolution)
    return nil if value.nil? || continuous?(question)

    pmf, bucket = pmf_and_bucket(question, value, resolution)
    return nil if bucket.nil?
    return (value - bucket)**2 if question.type == 'binary'

    pmf.each_with_index.sum { |p, i| (p - (i == bucket ? 1 : 0))**2 }
  end

  # Where the outcome fell in a numeric/discrete forecast's CDF (0..1).
  def pit(question, cdf, resolution)
    case resolution.to_s
    when 'below_lower_bound' then 0.0
    when 'above_upper_bound' then 1.0
    else
      x = Float(resolution, exception: false)
      x && question.cdf_at(cdf, x)
    end
  end

  # A stage's value in one form per type: P(yes) for binary, probabilities in
  # option order for multiple choice, a CDF for numeric/discrete. Accepts the
  # run record's parsed `value` (probability, option map, or percentile map)
  # or a submitted payload / Metaculus forecast_values. Nil if unusable.
  def normalize(question, value)
    return nil if value.nil?

    case question.type
    when 'binary'
      p = value.is_a?(Array) ? value.last : value
      p && Float(p).clamp(MIN_PROBABILITY, 1 - MIN_PROBABILITY)
    when 'multiple_choice'
      probs = value.is_a?(Hash) ? option_probabilities(question, value) : value
      probs && clamp_probabilities(probs)
    when 'numeric', 'discrete'
      return value if value.is_a?(Array)

      question.continuous_cdf(value.to_h { |k, v| [Float(k), Float(v)] })
    end
  rescue ArgumentError, TypeError, NoMethodError, ZeroDivisionError
    nil
  end

  # Distance between two normalized forecasts, in 0..1: the probability gap
  # (binary), total variation (multiple choice), or the largest CDF gap
  # (numeric/discrete).
  def distance(question, left, right)
    return nil if left.nil? || right.nil?

    case question.type
    when 'binary' then (left - right).abs
    when 'multiple_choice' then left.zip(right).sum { |x, y| (x - y).abs } / 2
    else left.zip(right).map { |x, y| (x - y).abs }.max
    end
  end

  # ─── One question ───────────────────────────────────────────────────────────

  # Every stage's score for one run against its resolution. Returns nil for a
  # question that didn't resolve (annulled, ambiguous) or whose outcome can't
  # be placed.
  def question_scores(run, resolution)
    return nil unless resolution && resolution['status'] == 'resolved'

    question = Metaculus::Question.new(data: run['question'])
    outcome = resolution['resolution']
    stages = run['stages'] || {}

    originals = stage_values(question, stages['forecast'])
    revisions = stage_values(question, stages['revision'])
    consensus = normalize(question, stages.dig('consensus', 'value'))
    submitted = normalize(question, submitted_value(question, run))
    # Before schema 3 the consensus was always what was submitted.
    consensus ||= submitted if run['submitted_from'].nil?
    submitted ||= consensus if run['submitted_from'].nil?
    community = community_value(question)

    entry = ->(value) { score_entry(question, value, outcome) }
    scored = {
      'forecast' => originals.transform_values(&entry),
      'revision' => revisions.transform_values(&entry),
      'pool' => entry.call(stages.dig('pool', 'value')&.then { |v| normalize(question, v) } ||
                           pool(question, stages['revision'], run['mechanical_baseline'])),
      'pool_original' => entry.call(pool(question, stages['forecast'], run['mechanical_baseline'])),
      'consensus' => entry.call(consensus),
      'submitted' => entry.call(submitted),
      'community' => community && entry.call(community)
    }
    return nil unless scored.dig('submitted', 'score')

    {
      'post_id' => run['post_id'],
      'title' => run['title'],
      'type' => question.type,
      'options' => question.options,
      'prompt_version' => run['prompt_version'],
      'submitted_from' => run['submitted_from'] || 'consensus',
      'tournaments' => resolution['tournaments'],
      'resolution' => outcome,
      'stages' => scored,
      'disagreement' => revisions.values.combination(2).filter_map { |a, b| distance(question, a, b) }.max,
      'revision_moves' => revisions.to_h { |provider, value| [provider, distance(question, originals[provider], value)] },
      'metaculus' => {
        'spot_baseline_score' => resolution.dig('score_data', 'spot_baseline_score'),
        'spot_peer_score' => resolution.dig('score_data', 'spot_peer_score')
      }
    }
  end

  def score_entry(question, value, outcome)
    return nil if value.nil?

    entry = { 'score' => spot_score(question, value, outcome), 'brier' => brier(question, value, outcome) }
    case question.type
    when 'binary' then entry['p_yes'] = value
    when 'multiple_choice' then entry['probabilities'] = value
    else
      entry['p50'] = question.cdf_quantile(value, 0.5)
      entry['pit'] = pit(question, value, outcome)
    end
    entry
  end

  # ─── Across questions ───────────────────────────────────────────────────────

  # Aggregates over question_scores results (nils dropped).
  def summary(scores)
    scores = scores.compact
    {
      'n' => scores.length,
      'by_type' => scores.map { |s| s['type'] }.tally,
      'stages' => stage_means(scores),
      'comparisons' => comparisons(scores),
      'calibration' => calibration(scores),
      'calibration_by_prompt_version' => scores.group_by { |s| s['prompt_version'] }
                                               .transform_values { |group| calibration(group) },
      'pit' => pit_histogram(scores),
      'disagreement' => disagreement(scores),
      'metaculus_check' => metaculus_check(scores)
    }
  end

  # Mean score per stage, overall and by question type.
  def stage_means(scores)
    labelled = scores.flat_map { |s| stage_labels(s).map { |label, entry| [label, s['type'], entry['score']] } }
    labelled.select! { |row| row[2] }
    labelled.group_by(&:first).transform_values do |rows|
      {
        'n' => rows.length,
        'mean' => mean(rows.map(&:last)),
        'by_type' => rows.group_by { |row| row[1] }.transform_values { |r| { 'n' => r.length, 'mean' => mean(r.map(&:last)) } }
      }
    end
  end

  # Paired score differences (a - b) on questions where both stages scored.
  def comparisons(scores)
    providers = scores.flat_map { |s| s['stages']['revision'].keys }.uniq.sort
    pairs = providers.map { |p| ["revision:#{p} vs forecast:#{p}", %W[revision #{p}], %W[forecast #{p}]] }
    pairs += [
      ['consensus vs pool', %w[consensus], %w[pool]],
      ['pool vs pool_original', %w[pool], %w[pool_original]],
      ['consensus vs community', %w[consensus], %w[community]],
      ['submitted vs community', %w[submitted], %w[community]]
    ]
    pairs += providers.map { |p| ["consensus vs revision:#{p}", %w[consensus], %W[revision #{p}]] }
    pairs.to_h do |label, a_path, b_path|
      diffs = scores.filter_map do |s|
        a = s['stages'].dig(*a_path, 'score')
        b = s['stages'].dig(*b_path, 'score')
        a - b if a && b
      end
      [label, paired(diffs)]
    end
  end

  # Reliability bins for the submitted forecast: binary P(yes), and every
  # multiple choice option as its own event.
  def calibration(scores)
    events = scores.flat_map do |s|
      entry = s['stages']['submitted']
      case s['type']
      when 'binary' then [[entry['p_yes'], s['resolution'].to_s.downcase == 'yes' ? 1 : 0]]
      when 'multiple_choice'
        options = s.fetch('options', nil)
        Array(entry['probabilities']).each_with_index.map { |p, i| [p, options && options[i] == s['resolution'] ? 1 : 0] }
      else []
      end
    end
    bins = events.group_by { |p, _| [(p * CALIBRATION_BINS).floor, CALIBRATION_BINS - 1].min }
    bins.sort.map do |bin, rows|
      {
        'bin' => format('%<lo>d-%<hi>d%%', lo: bin * 100 / CALIBRATION_BINS, hi: (bin + 1) * 100 / CALIBRATION_BINS),
        'n' => rows.length,
        'mean_forecast' => mean(rows.map(&:first)),
        'observed' => mean(rows.map(&:last))
      }
    end
  end

  # Deciles of where numeric/discrete outcomes fell in the submitted CDF. A
  # calibrated forecaster fills them evenly; mass at both ends means too narrow.
  def pit_histogram(scores)
    pits = scores.filter_map { |s| s['stages'].dig('submitted', 'pit') }
    counts = Array.new(10, 0)
    pits.each { |p| counts[[(p * 10).floor, 9].min] += 1 }
    { 'n' => pits.length, 'deciles' => counts }
  end

  # Does forecaster disagreement (after revision) predict a low submitted
  # score? Per type, since score scales differ.
  def disagreement(scores)
    scores.group_by { |s| s['type'] }.transform_values do |group|
      rows = group.filter_map { |s| [s['disagreement'], s['stages']['submitted']['score']] if s['disagreement'] }
      next { 'n' => rows.length } if rows.length < 2

      sorted = rows.sort_by(&:first)
      half = sorted.length / 2
      {
        'n' => rows.length,
        'correlation' => correlation(rows.map(&:first), rows.map(&:last)),
        'low_disagreement_mean' => mean(sorted.first(half).map(&:last)),
        'high_disagreement_mean' => mean(sorted.last(sorted.length - half).map(&:last))
      }
    end
  end

  # Our score for the submitted forecast against Metaculus's
  # spot_baseline_score for the same question: a check that scores here match
  # the platform's.
  def metaculus_check(scores)
    diffs = scores.filter_map do |s|
      ours = s['stages'].dig('submitted', 'score')
      theirs = s.dig('metaculus', 'spot_baseline_score')
      (ours - theirs).abs if ours && theirs
    end
    { 'n' => diffs.length, 'mean_abs_diff' => mean(diffs), 'max_abs_diff' => diffs.max }
  end

  # ─── Questions for full reasoning ───────────────────────────────────────────

  WORST_MISSES = 5
  OVERRIDE_MARGIN = 25.0
  LARGE_MOVE = 0.15
  MAX_EXCERPTS = 10

  # { post_id => [reasons] } for the questions whose full reasoning the retro
  # should see: the worst submitted scores, a forecaster beating the submitted
  # forecast by OVERRIDE_MARGIN or more, and revisions that moved LARGE_MOVE
  # or more.
  # Worst misses come first; at most limit questions.
  def select_for_excerpts(scores, worst: WORST_MISSES, override_margin: OVERRIDE_MARGIN,
                          large_move: LARGE_MOVE, limit: MAX_EXCERPTS)
    scores = scores.compact
    reasons = Hash.new { |h, k| h[k] = [] }

    scores.sort_by { |s| s['stages']['submitted']['score'] }.first(worst).each do |s|
      reasons[s['post_id']] << format('among the %<w>d lowest submitted scores (%<s>.0f)', w: worst, s: s['stages']['submitted']['score'])
    end

    overrides = scores.filter_map do |s|
      best = s['stages']['revision'].select { |_, e| e && e['score'] }.max_by { |_, e| e['score'] }
      next unless best

      margin = best[1]['score'] - s['stages']['submitted']['score']
      [s, best[0], margin] if margin >= override_margin
    end
    overrides.sort_by { |_, _, margin| -margin }.each do |s, provider, margin|
      reasons[s['post_id']] << format('the submitted forecast overrode %<p>s (it scored %<m>.0f higher)', p: provider, m: margin)
    end

    moves = scores.flat_map do |s|
      s['revision_moves'].filter_map { |provider, move| [s, provider, move] if move && move >= large_move }
    end
    moves.sort_by { |_, _, move| -move }.each do |s, provider, move|
      reasons[s['post_id']] << format('%<p>s moved %<m>.2f in revision', p: provider, m: move)
    end

    reasons.first(limit).to_h
  end

  # ─── Parser repairs ─────────────────────────────────────────────────────────

  # How often the parser had to repair a stage's output (run record schema 2+
  # records `repairs` on each stage entry; older records count as not
  # recorded), and, on resolved questions, the scores of repaired vs clean
  # outputs. runs: submitted run records; scores: question_scores results.
  def repair_summary(runs, scores = [])
    rows = runs.flat_map { |run| repair_rows(run) }
    scores_by_post = scores.compact.to_h { |s| [s['post_id'], s] }
    scored = rows.filter_map do |post_id, label, repairs|
      score = scores_by_post[post_id]&.then { |s| stage_score(s, label) }
      [label, repairs.any?, score] if score
    end
    {
      'runs' => runs.length,
      'runs_recorded' => runs.count { |run| repair_rows(run).any? },
      'by_label' => rows.group_by { |_, label, _| label }.transform_values { |group| repair_rate(group.map(&:last)) },
      'by_stage' => rows.group_by { |_, label, _| label.split(':').first }.transform_values { |group| repair_rate(group.map(&:last)) },
      'scores' => %w[repaired clean].to_h do |kind|
        values = scored.select { |_, repaired, _| repaired == (kind == 'repaired') }.map(&:last)
        [kind, { 'n' => values.length, 'mean' => mean(values) }]
      end
    }
  end

  # [[post_id, label, repairs], ...] for each stage entry that recorded repairs.
  def repair_rows(run)
    stages = run['stages'] || {}
    entries = %w[forecast revision].flat_map do |stage|
      (stages[stage] || {}).map { |provider, entry| ["#{stage}:#{provider}", entry] }
    end
    entries << ['consensus', stages['consensus']]
    entries.filter_map do |label, entry|
      [run['post_id'], label, entry['repairs']] if entry.is_a?(Hash) && entry['repairs'].is_a?(Array)
    end
  end

  def repair_rate(repair_lists)
    repaired = repair_lists.count(&:any?)
    {
      'n' => repair_lists.length,
      'repaired' => repaired,
      'rate' => repair_lists.empty? ? nil : repaired.to_f / repair_lists.length,
      'kinds' => repair_lists.flatten.map { |r| r['kind'] }.tally
    }
  end

  def stage_score(score, label)
    stage, provider = label.split(':', 2)
    entry = provider ? score.dig('stages', stage, provider) : score.dig('stages', stage)
    entry && entry['score']
  end

  def repair_report(summary)
    lines = ['### Parser repairs (share of stage outputs the parser had to fix)', '']
    if summary['runs_recorded'].zero?
      lines << "Not recorded in any of #{summary['runs']} runs (repairs are recorded from run record schema 2)."
      return lines.join("\n")
    end

    lines << "Recorded in #{summary['runs_recorded']} of #{summary['runs']} runs." << ''
    lines << 'stage | n | repaired | rate | kinds'
    rows = summary['by_stage'].sort_by { |label, _| stage_order(label) } +
           summary['by_label'].select { |label, _| label.include?(':') }.sort_by { |label, _| [stage_order(label), label] }
    rows.each do |label, stats|
      lines << format('%<l>s | %<n>d | %<r>d | %<p>.1f%% | %<k>s', l: label, n: stats['n'], r: stats['repaired'],
                                                                   p: stats['rate'] * 100, k: fmt_tally(stats['kinds']))
    end
    scores = summary['scores']
    if scores.values.any? { |s| s['n'].positive? }
      cells = scores.map { |kind, s| s['mean'] ? format('%<k>s %<m>.1f (n=%<n>d)', k: kind, m: s['mean'], n: s['n']) : "#{kind} - (n=0)" }
      lines << '' << "Mean spot baseline score of repaired vs clean stage outputs: #{cells.join(', ')}"
    end
    lines.join("\n")
  end

  # ─── Report ─────────────────────────────────────────────────────────────────

  # Plain-text tables for the terminal and the retro prompt.
  def report(summary)
    lines = ["Scored #{summary['n']} resolved questions with run records (#{fmt_tally(summary['by_type'])})."]
    check = summary['metaculus_check']
    if check['n'].positive?
      lines << format('Check against Metaculus spot_baseline_score: mean |diff| %<m>.2f, max %<x>.2f over %<n>d questions.',
                      m: check['mean_abs_diff'], x: check['max_abs_diff'], n: check['n'])
    end

    lines << '' << '### Mean spot baseline score by stage (higher is better)' << ''
    types = summary['by_type'].keys.sort
    lines << ['stage', 'n', 'all', *types].join(' | ')
    summary['stages'].sort_by { |label, _| stage_order(label) }.each do |label, stats|
      per_type = types.map { |t| (s = stats['by_type'][t]) ? format('%<m>.1f (%<n>d)', m: s['mean'], n: s['n']) : '-' }
      lines << [label, stats['n'], format('%.1f', stats['mean']), *per_type].join(' | ')
    end
    lines << "(community: #{community_note(summary)})"

    lines << '' << '### Paired comparisons (a - b on questions where both scored)' << ''
    lines << 'comparison | n | mean diff | a better | b better'
    summary['comparisons'].each do |label, stats|
      next if stats['n'].zero?

      lines << format('%<l>s | %<n>d | %<d>+.1f | %<w>d | %<x>d', l: label, n: stats['n'], d: stats['mean'], w: stats['wins'], x: stats['losses'])
    end

    lines << '' << '### Calibration of the submitted forecast (binary P(yes); multiple choice options as events)' << ''
    lines << 'bin | n | mean forecast | observed'
    summary['calibration'].each do |row|
      lines << format('%<b>s | %<n>d | %<f>.2f | %<o>.2f', b: row['bin'], n: row['n'], f: row['mean_forecast'], o: row['observed'])
    end
    if summary['calibration_by_prompt_version'].length > 1
      summary['calibration_by_prompt_version'].each do |version, rows|
        cells = rows.map { |r| format('%<b>s n=%<n>d %<f>.2f→%<o>.2f', b: r['bin'], n: r['n'], f: r['mean_forecast'], o: r['observed']) }
        lines << "prompt_version #{version}: #{cells.join('; ')}"
      end
    end

    pit = summary['pit']
    if pit['n'].positive?
      lines << '' << '### Where numeric/discrete outcomes fell in the submitted CDF (deciles)' << ''
      lines << "#{pit['deciles'].join(' ')} (n=#{pit['n']}; even = calibrated, heavy ends = too narrow, heavy middle = too wide)"
    end

    lines << '' << '### Does forecaster disagreement predict a low submitted score?' << ''
    summary['disagreement'].sort.each do |type, stats|
      lines << if stats['correlation']
                 format('%<t>s: n=%<n>d, correlation %<r>+.2f; mean score %<lo>.1f at low disagreement vs %<hi>.1f at high',
                        t: type, n: stats['n'], r: stats['correlation'], lo: stats['low_disagreement_mean'], hi: stats['high_disagreement_mean'])
               else
                 "#{type}: n=#{stats['n']} (too few to compare)"
               end
    end
    lines.join("\n")
  end

  # ─── Helpers ────────────────────────────────────────────────────────────────

  def continuous?(question)
    %w[numeric discrete].include?(question.type)
  end

  def pmf_and_bucket(question, value, resolution)
    case question.type
    when 'binary'
      outcome = { 'yes' => 1, 'no' => 0 }[resolution.to_s.downcase]
      [[1 - value, value], outcome]
    when 'multiple_choice'
      [value, Array(question.options).index(resolution.to_s)]
    else
      pmf = [value.first, *value.each_cons(2).map { |a, b| b - a }, 1 - value.last]
      [pmf, continuous_bucket(question, resolution, pmf.length)]
    end
  end

  # Bucket index into a numeric/discrete PMF: 0 below the range, the last
  # bucket above it, otherwise the grid interval holding the outcome.
  def continuous_bucket(question, resolution, pmf_length)
    case resolution.to_s
    when 'below_lower_bound' then 0
    when 'above_upper_bound' then pmf_length - 1
    else
      x = Float(resolution, exception: false)
      xs = question.data.dig('question', 'scaling', 'continuous_range')
      return nil if x.nil? || xs.nil? || xs.empty?
      return 0 if x < xs.first
      return pmf_length - 1 if x > xs.last

      [xs.rindex { |v| v <= x }, xs.length - 2].min + 1
    end
  end

  def option_probabilities(question, value)
    options = question.options
    return nil unless options

    lookup = value.to_h { |k, v| [k.to_s.strip.downcase, v] }
    probs = options.map { |o| lookup[o.to_s.strip.downcase] }
    probs.any?(&:nil?) ? nil : probs.map { |p| Float(p) }
  end

  def clamp_probabilities(probs)
    clamped = probs.map { |p| [p, MIN_PROBABILITY].max }
    total = clamped.sum
    clamped.map { |p| p / total }
  end

  # { provider => normalized value } for a stage of the run record.
  def stage_values(question, stage)
    (stage || {}).to_h { |provider, entry| [provider, normalize(question, entry && entry['value'])] }
                 .compact
  end

  def submitted_value(question, run)
    payload = Array(run.dig('submission', 'forecast')).first
    return nil unless payload

    case question.type
    when 'binary' then payload['probability_yes']
    when 'multiple_choice' then payload['probability_yes_per_category']
    else payload['continuous_cdf']
    end
  end

  # The community aggregate in the run's question snapshot, at forecast time.
  # Usually nil: Metaculus hides it from the bot on our tournaments.
  def community_value(question)
    _, latest = ResolutionRecord.community_aggregate(question.data['question'] || {})
    return nil unless latest

    value = case question.type
            when 'binary' then latest['forecast_values']&.last || latest['centers']&.first
            else latest['forecast_values']
            end
    normalize(question, value)
  end

  # The mechanical pool of a stage, normalized for scoring (see pooled_value).
  def pool(question, stage, baseline_text)
    normalize(question, pooled_value(question, stage, baseline_text))
  end

  # The mechanical pool of a stage as consensus.rb computes it (log-odds,
  # softmax-of-log or quantile averaging), with the extremization factor the
  # run recorded in its baseline text (default 1). Returned in the record's
  # own value shape: P(yes), { option => probability } in option order, or a
  # { "percentile" => value } map. Nil when nothing can be pooled.
  def pooled_value(question, stage, baseline_text)
    entries = (stage || {}).values.filter_map { |e| e && e['value'] }
    return nil if entries.empty?

    a = extremization(baseline_text)
    case question.type
    when 'binary'
      Aggregation.pool_binary(entries.map { |v| Float(v) }, a: a)
    when 'multiple_choice'
      # Map labels to the question's options first, so a forecaster that
      # spells an option differently still pools.
      probs = entries.filter_map { |v| v.is_a?(Hash) ? option_probabilities(question, v) : v }
      return nil if probs.empty?

      pooled = Aggregation.pool_multiple_choice(probs.map { |p| p.each_with_index.to_h { |v, i| [i, v] } }, a: a)
      question.options.zip(pooled.sort.map(&:last)).to_h
    else
      keys = entries.first.keys.sort_by { |k| Float(k) }
      arrays = entries.map { |v| keys.map { |k| Float(v.fetch(k)) } }
      keys.zip(Aggregation.pool_numeric(arrays)).to_h
    end
  rescue ArgumentError, KeyError, TypeError, NoMethodError
    nil
  end

  # Extremization factor named in a mechanical_baseline text ("a=1.5"), else 1.
  def extremization(baseline_text)
    baseline_text.to_s[/a=([\d.]+)/, 1]&.to_f || Aggregation::DEFAULT_EXTREMIZATION_FACTOR
  end

  def stage_labels(score)
    stages = score['stages']
    labels = stages['forecast'].map { |p, e| ["forecast:#{p}", e] } +
             stages['revision'].map { |p, e| ["revision:#{p}", e] }
    labels += %w[pool_original pool consensus submitted community].map { |name| [name, stages[name]] }
    labels.select { |_, entry| entry }
  end

  def stage_order(label)
    %w[forecast revision pool_original pool consensus submitted community].index(label.split(':').first) || 99
  end

  def community_note(summary)
    n = summary.dig('stages', 'community', 'n').to_i
    n.positive? ? "scored on #{n} questions" : 'not available; Metaculus hides the aggregate from the bot'
  end

  def paired(diffs)
    { 'n' => diffs.length, 'mean' => mean(diffs), 'wins' => diffs.count(&:positive?), 'losses' => diffs.count(&:negative?) }
  end

  def mean(values)
    values.empty? ? nil : values.sum.to_f / values.length
  end

  # Pearson correlation, or nil when either side is constant.
  def correlation(x_values, y_values)
    mx = mean(x_values)
    my = mean(y_values)
    sx = Math.sqrt(x_values.sum { |x| (x - mx)**2 })
    sy = Math.sqrt(y_values.sum { |y| (y - my)**2 })
    return nil if sx.zero? || sy.zero?

    x_values.zip(y_values).sum { |x, y| (x - mx) * (y - my) } / (sx * sy)
  end

  def fmt_tally(tally)
    tally.sort.map { |type, n| "#{n} #{type}" }.join(', ')
  end
end
