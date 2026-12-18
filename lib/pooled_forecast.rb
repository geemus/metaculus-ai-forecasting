# frozen_string_literal: true

require_relative 'aggregation'
require_relative 'helpers/response'

# The mechanical pool of a set of forecasts: log-odds mean for binary,
# softmax-of-log mean for multiple choice, quantile average for numeric and
# discrete (lib/aggregation.rb). consensus.rb submits it, because the LLM
# consensus's edits to it lost score (MiniBench: -0.85 a question, 21 better
# and 30 worse); the consensus still runs, unsubmitted, so retros can retest
# that. The same pool is the mechanical baseline shown to the revision and
# consensus prompts (mechanical_baseline in lib/utility.rb).
#
# It answers the value methods of a Response (probability, percentiles,
# probabilities, content), so Question#submit and CommentBuilder accept
# either one.
class PooledForecast
  MIN_FORECASTS = 2
  # Metaculus accepts probabilities in [0.001, 0.999].
  MIN_PROBABILITY = 0.001
  PERCENTILE_KEYS = ResponseHelpers::EXPECTED_PERCENTILE_KEYS

  attr_reader :question, :excluded

  # The pool, or nil with a warning when fewer than MIN_FORECASTS forecasts
  # have a complete value to pool.
  def self.build(question, forecasts)
    new(question, forecasts)
  rescue ArgumentError => e
    warn "WARNING: no mechanical pool: #{e.message}"
    nil
  end

  # A forecast is pooled only if its whole value parses: every percentile,
  # or a probability for every option. The rest are left out, by provider,
  # in #excluded, so one unparseable forecast can't skew the pool.
  def initialize(question, forecasts)
    @question = question
    @excluded = {}
    @values = {}
    forecasts.each do |forecast|
      @values[forecast.provider.to_s] = parse(forecast)
    rescue StandardError => e
      @excluded[forecast.provider.to_s] = "#{e.class}: #{e.message}"
    end
    return if @values.size >= MIN_FORECASTS

    raise ArgumentError, "#{@values.size} of #{forecasts.size} forecasts parsed, #{MIN_FORECASTS} needed (#{@excluded})"
  end

  def provider = :pool

  # The providers whose forecasts are in the pool.
  def providers = @values.keys

  def probability
    @probability ||= Aggregation.pool_binary(@values.values).clamp(MIN_PROBABILITY, 1 - MIN_PROBABILITY)
  end

  # { option => probability } in the question's option order, each at least
  # MIN_PROBABILITY, summing to 1.
  def probabilities
    @probabilities ||= begin
      pooled = Aggregation.pool_multiple_choice(@values.values.map { |probs| question.options.zip(probs).to_h })
      floored = pooled.transform_values { |p| [p, MIN_PROBABILITY].max }
      total = floored.values.sum
      floored.transform_values { |p| p / total }
    end
  end

  # { percentile => value }, the quantile average of each percentile.
  def percentiles
    @percentiles ||= PERCENTILE_KEYS.zip(Aggregation.pool_numeric(@values.values)).to_h
  end

  # The value in the run record's shape (RunRecord.parsed_value).
  def value
    case question.type
    when 'binary' then probability
    when 'multiple_choice' then probabilities
    else percentiles.transform_keys(&:to_s)
    end
  end

  # The pool in the forecasters' own output format, so the comment's Final
  # Forecast section reads it like a model's answer.
  def content
    case question.type
    when 'binary'
      "<probability>\n#{(probability * 100).round(1)}%\n</probability>"
    when 'multiple_choice'
      lines = probabilities.map { |option, p| "#{option}: #{(p * 100).round(1)}%" }
      "<probabilities>\n#{lines.join("\n")}\n</probabilities>"
    else
      unit = question.units.to_s.empty? ? '' : " #{question.units}"
      lines = percentiles.map { |k, v| "Percentile #{k.to_s.rjust(2)}: #{v.round(3)}#{unit}" }
      "<percentiles>\n#{lines.join("\n")}\n</percentiles>"
    end
  end

  def stripped_content(*) = content

  def repairs = []

  private

  def parse(forecast)
    case question.type
    when 'binary'
      Float(forecast.probability)
    when 'multiple_choice'
      option_probabilities(forecast.probabilities)
    when 'numeric', 'discrete'
      percentiles = forecast.percentiles
      missing = PERCENTILE_KEYS - percentiles.keys
      raise ArgumentError, "missing percentiles #{missing}" unless missing.empty?

      PERCENTILE_KEYS.map { |k| Float(percentiles[k]) }
    else
      raise ArgumentError, "no pool for #{question.type} questions"
    end
  end

  # Probabilities in the question's option order, matching labels without
  # regard to case or surrounding space (as Scoring.option_probabilities).
  def option_probabilities(probabilities)
    lookup = probabilities.to_h { |label, p| [label.to_s.strip.downcase, p] }
    question.options.map do |option|
      Float(lookup.fetch(option.to_s.strip.downcase) { raise ArgumentError, "no probability for option #{option.inspect}" })
    end
  end
end
