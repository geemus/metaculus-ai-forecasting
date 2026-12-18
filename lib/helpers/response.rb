# frozen_string_literal: true

require 'digest'
require 'json'

require_relative '../aggregation'
require_relative '../prompt_version'

# Parses forecast values (probability, percentiles, probabilities) and XML-tagged
# sections out of an LLM response's text content.
module ResponseHelpers
  def extracted_content(*tags)
    extract_xml(content, *tags).last
  end

  EXPECTED_PERCENTILE_KEYS = [5, 10, 20, 25, 30, 40, 50, 60, 70, 75, 80, 90, 95].freeze

  def percentiles
    @percentiles ||= begin
      percentiles = {}
      extracted_content('percentiles').split("\n").each do |line|
        line = line.strip
        next if line.empty?

        # Only "Percentile 50: 136" (or "50: 136") lines: a block can sweep
        # in prose when the response also quotes the tag (47108), and a
        # stray "2. ..." line must not be read as percentile 2.
        match = line.match(/\A(?:Percentile\s+)?(\d+)\s*:\s*(\S*)/i)
        next unless match

        key = match[1].to_i
        number = parse_percentile_value(match[2], key)
        percentiles[key] = number if number
      end

      missing = EXPECTED_PERCENTILE_KEYS - percentiles.keys
      unless missing.empty?
        warn "WARNING: missing percentiles #{missing}"
        add_repair('missing_percentiles', missing)
      end

      sorted_pairs = percentiles.sort_by { |k, _| k }
      sorted_values = sorted_pairs.map { |_, v| v }
      unless sorted_values == sorted_values.sort
        warn "WARNING: percentile values are not monotonically increasing: #{percentiles.inspect}"
        # Enforce monotonicity by clamping each value to be at least the previous
        enforced = sorted_values.each_with_object([]) do |v, acc|
          acc << (acc.empty? ? v : [v, acc.last].max)
        end
        if enforced != sorted_values
          add_repair('monotonic_enforced', sorted_pairs.to_h { |k, v| [k.to_s, v] })
          percentiles = sorted_pairs.map { |k, _| k }.zip(enforced).to_h
          warn "WARNING: enforced monotonic percentiles: #{percentiles.inspect}"
        end
      end

      percentiles
    end
  end

  def probabilities
    @probabilities ||= begin
      probabilities = {}
      extracted_content('probabilities').split("\n").each do |line|
        line = line.strip
        next if line.empty?

        key, value = line.rpartition(': ').values_at(0, 2)
        probabilities[key.strip] = parse_probability(value, label: key.strip)
      end
      check_probabilities_sum(probabilities)
      probabilities
    end
  end

  # Multiple-choice sums outside this range are recorded as a repair (pooling
  # renormalizes later; the parsed values are left as written).
  PROBABILITIES_SUM_RANGE = (0.99..1.01)

  def probability
    @probability ||= begin
      probability = parse_probability(extracted_content('probability'))
      clamped = probability.clamp(Aggregation::EPSILON, 1.0 - Aggregation::EPSILON)
      if clamped != probability
        warn "WARNING: probability #{probability} clamped to #{clamped}"
        add_repair('probability_clamped', { 'from' => probability, 'to' => clamped })
      end
      clamped
    end
  end

  # Parse a probability string that may be written as "45%", "45", or "0.45".
  # A bare number greater than 1 is treated as a percentage so the model
  # forgetting the % sign doesn't get clamped to 99.9%.
  def parse_probability(text, label: nil)
    value = text.to_f
    if text.include?('%')
      value /= 100.0
    elsif value > 1.0
      add_repair('percent_inferred', { 'option' => label, 'text' => text.strip }.compact)
      value /= 100.0
    end
    value
  end

  # What the parser had to fix to get a usable value: [{kind, detail}, ...],
  # filled in as probability / percentiles / probabilities run (each once,
  # since they memoize). Empty when the output parsed cleanly.
  def repairs
    @repairs ||= []
  end

  def calibration_disclaimer
    @calibration_disclaimer ||= extracted_content('calibration_disclaimer')
  end

  def stripped_content(*tags)
    strip_xml(content, *tags)
  end

  # Prompt version this response was generated under (nil for responses
  # cached before stamping was added).
  def prompt_version
    data['prompt_version']
  end

  # Record the current prompt version on a freshly generated response,
  # before it is cached.
  def stamp_prompt_version!
    data.merge!(PromptVersion.stamp)
    self
  end

  # Record the request that produced this freshly generated response, before
  # it is cached: the system prompt (text and SHA-256), the other messages
  # exactly as sent, and the request parameters. Cached with the output, it
  # can never go stale relative to it.
  def record_request!(system:, messages:, params: {})
    data.merge!(ResponseHelpers.request_fields(system: system, messages: messages, params: params))
    self
  end

  # The fields record_request! stores, as a plain hash (tools_research.rb
  # builds its response JSON without a Response object).
  def self.request_fields(system:, messages:, params: {})
    {
      'system_prompt' => system,
      'system_prompt_sha' => system && Digest::SHA256.hexdigest(system),
      'messages' => JSON.parse(messages.to_json),
      'request' => JSON.parse(params.compact.to_json)
    }
  end

  def to_json(*)
    data.to_json(*)
  end

  private

  # Leading number of a percentile value, after thousands separators and any
  # prefix such as a currency or approximation sign ("$136", "~1,200"): a
  # unit after the number ("55%", "136USD") is ignored. Nil, with a repair,
  # when there is no number, so the key reads as missing rather than as 0
  # (46849: "$136" parsed as 0 and dragged the pool's median down by 134).
  def parse_percentile_value(text, key)
    cleaned = text.delete(',').tr('−', '-')
    stripped = cleaned.sub(/\A[^\d+\-.]+/, '')
    number = stripped[/\A[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?/i]
    if number.nil?
      warn "WARNING: no number in percentile #{key}: #{text.inspect}"
      add_repair('unparsed_value', { 'percentile' => key, 'text' => text })
      return nil
    end
    add_repair('prefix_stripped', { 'percentile' => key, 'text' => text }) if stripped != cleaned
    number.to_f
  end

  def add_repair(kind, detail)
    repairs << { 'kind' => kind, 'detail' => detail }
  end

  def check_probabilities_sum(probabilities)
    return if probabilities.empty?

    sum = probabilities.values.sum
    return if PROBABILITIES_SUM_RANGE.cover?(sum)

    warn "WARNING: probabilities sum to #{(sum * 100).round(2)}%"
    add_repair('probabilities_sum', { 'sum' => sum.round(6) })
  end
end
