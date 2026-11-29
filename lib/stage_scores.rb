# frozen_string_literal: true

require_relative 'aggregation'

# Counterfactual scoring of pipeline stages on resolved questions: what would
# each forecaster, each pooling rule, and the community have scored if it had
# been submitted instead of the consensus? Inputs come from the pipeline
# comment (per-forecaster blind and revised values) and from the Metaculus
# post (submitted forecast, community aggregate, resolution).
#
# Coverage by type follows what the comment records:
# - binary: every stage, scored in full (forecaster values are probabilities);
# - numeric/discrete: P50 error for every stage (the comment records forecaster
#   P50s only), plus log score and interval coverage for the submitted CDF and
#   the community;
# - multiple choice: submitted vs community only (the comment records just
#   each forecaster's top option).
module StageScores
  # Metaculus clamps binary forecasts to [0.1%, 99.9%].
  BINARY_FLOOR = 0.001

  module_function

  # ─── Comment parsing ─────────────────────────────────────────────────

  # Per-forecaster attributes from <forecaster ...> elements. Values stay as
  # strings (e.g. "42.5%", "1234.0 units", "N/A"); see parse_number.
  def parse_forecasters(comment)
    comment.to_s.scan(/<forecaster\s([^>]*)>/).map do |(attrs)|
      attrs.scan(/(\w+)="([^"]*)"/).to_h { |k, v| [k.to_sym, unescape(v)] }
    end
  end

  # How a question's comment parsed, for the diagnostics line: :unavailable
  # (my_comment's fallback text), :forecasters (parsed), :escaped (the tags
  # arrived HTML-escaped, so the parser can't see them), or :no_forecasters.
  def comment_status(comment)
    text = comment.to_s
    return :unavailable if text.empty? || text.start_with?('Comments unavailable')
    return :forecasters if parse_forecasters(text).any?
    return :escaped if text.include?('&lt;forecaster')

    :no_forecasters
  end

  # Leading number of a formatted value: "42.5%" → 42.5, "1.2e3 kt" → 1200.0.
  def parse_number(value)
    Float(value.to_s.strip[/\A-?[\d.]+(?:e[-+]?\d+)?/i] || '', exception: false)
  end

  def unescape(value)
    value.gsub('&quot;', '"').gsub('&lt;', '<').gsub('&gt;', '>').gsub('&amp;', '&')
  end

  # ─── Scores ──────────────────────────────────────────────────────────

  # Metaculus baseline-score scale: 0 for 50%, 100 for certainty on the outcome.
  def binary_log_score(p_yes, outcome)
    p = (outcome == 1 ? p_yes : 1 - p_yes).clamp(BINARY_FLOOR, 1 - BINARY_FLOOR)
    100 * (1 + Math.log2(p))
  end

  def brier(p_yes, outcome)
    (p_yes - outcome)**2
  end

  # Log of the CDF's probability mass in the bin holding the resolution,
  # relative to a uniform forecast over the same bins (0 = no better than
  # uniform). Out-of-bounds resolutions use the mass beyond that bound.
  def continuous_log_score(cdf, xaxis, resolution)
    bins = cdf.length - 1
    mass = case resolution
           when :above then 1 - cdf.last
           when :below then cdf.first
           else
             i = (xaxis.index { |x| x >= resolution } || bins).clamp(1, bins)
             cdf[i] - cdf[i - 1]
           end
    Math.log([mass, 1e-9].max * bins)
  end

  # ─── Per-question variants ───────────────────────────────────────────

  # { variant name => P(Yes) } for a resolved binary question.
  def binary_variants(submitted:, community:, forecasters:)
    variants = {}
    variants['submitted (consensus)'] = submitted if submitted
    variants['community'] = community if community

    blind = {}
    revised = {}
    forecasters.each do |f|
      b = parse_number(f[:pre_revision])
      r = parse_number(f[:value])
      blind[f[:provider]] = b / 100 if b
      revised[f[:provider]] = r / 100 if r
    end
    blind.each { |provider, p| variants["#{provider} blind"] = p }
    revised.each { |provider, p| variants["#{provider} revised"] = p }

    add_pools(variants, 'blind', blind.values)
    add_pools(variants, 'revised', revised.values)
    variants
  end

  def add_pools(variants, stage, probs)
    return if probs.length < 2

    clamped = probs.map { |p| p.clamp(BINARY_FLOOR, 1 - BINARY_FLOOR) }
    variants["pool #{stage} (log-odds mean)"] = Aggregation.pool_binary(clamped, a: 1.0)
    variants["pool #{stage} (log-odds, a=1.5)"] = Aggregation.pool_binary(clamped, a: 1.5)
    variants["pool #{stage} (median)"] = median(probs)
  end

  # { variant name => P50 } for a numeric/discrete question.
  def p50_variants(submitted_p50:, community_p50:, forecasters:)
    variants = {}
    variants['submitted (consensus)'] = submitted_p50 if submitted_p50
    variants['community'] = community_p50 if community_p50
    blind = {}
    revised = {}
    forecasters.each do |f|
      b = parse_number(f[:pre_revision])
      r = parse_number(f[:value])
      blind[f[:provider]] = b if b
      revised[f[:provider]] = r if r
    end
    blind.each { |provider, v| variants["#{provider} blind"] = v }
    revised.each { |provider, v| variants["#{provider} revised"] = v }
    variants['pool blind (mean P50)'] = mean(blind.values) if blind.length >= 2
    variants['pool revised (mean P50)'] = mean(revised.values) if revised.length >= 2
    variants
  end

  # ─── Summaries ───────────────────────────────────────────────────────

  # rows: [{ id:, scores: { variant => score } }]. Each variant is compared
  # with the reference on the questions both scored (paired), since variants
  # cover different question sets. higher_is_better flips win counting.
  def summarize(rows, reference: 'submitted (consensus)', higher_is_better: true)
    variants = rows.flat_map { |r| r[:scores].keys }.uniq
    variants.map do |variant|
      scored = rows.select { |r| r[:scores].key?(variant) }
      paired = scored.select { |r| r[:scores].key?(reference) }
      diffs = paired.map { |r| r[:scores][variant] - r[:scores][reference] }
      diffs = diffs.map(&:-@) unless higher_is_better
      {
        variant: variant,
        n: scored.length,
        mean: mean(scored.map { |r| r[:scores][variant] }),
        paired_n: paired.length,
        vs_reference: diffs.empty? ? nil : mean(diffs),
        wins: diffs.count(&:positive?),
        losses: diffs.count(&:negative?)
      }
    end
  end

  def mean(values)
    values.empty? ? nil : values.sum / values.length.to_f
  end

  def median(values)
    sorted = values.sort
    mid = sorted.length / 2
    sorted.length.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
  end
end
