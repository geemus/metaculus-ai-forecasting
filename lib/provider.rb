# frozen_string_literal: true

require 'json'

require './lib/open_router'

# Maps provider names (:openai, :gemini, :deepseek, :anthropic) to OpenRouter
# clients and defines the forecaster ensemble.
module Provider
  # Forecaster ensemble. Single source of truth is forecasters.json, which
  # CI also reads directly (see .github/workflows/forecast.yml).
  FORECASTERS_PATH = File.expand_path('../forecasters.json', __dir__)
  FORECASTERS = JSON.parse(File.read(FORECASTERS_PATH)).map(&:to_sym).freeze

  PROVIDERS = %i[anthropic deepseek gemini openai].freeze

  # OpenRouter provider routing for :deepseek. Pin DeepInfra as the primary
  # host to keep the forecaster consistent across runs. Fall back only to hosts
  # that honor every request parameter (reasoning, temperature) at fp8 or
  # better (fp4 and unknown-precision hosts, including DeepSeek's own API, are
  # excluded). The host that served each response is recorded in the pipeline
  # comment.
  # https://openrouter.ai/docs/guides/routing/provider-selection
  DEEPSEEK_ROUTING = {
    order: ['deepinfra'],
    allow_fallbacks: true,
    require_parameters: true,
    quantizations: %w[fp8 bf16 fp16 fp32]
  }.freeze

  class << self
    # Factory method to instantiate a provider
    # Usage: Provider.new(:anthropic, **args)
    def new(provider_symbol, **args)
      raise ArgumentError, "Unknown provider: #{provider_symbol}" unless PROVIDERS.include?(provider_symbol)

      # Every provider uses an OpenRouter ~*-latest alias so it tracks the
      # frontier without code changes; the resolved model is recorded per
      # forecaster in the pipeline comment (see CommentBuilder).
      case provider_symbol
      when :anthropic
        args[:model] ||= '~anthropic/claude-opus-latest'
      when :deepseek
        args[:model] ||= '~deepseek/deepseek-pro-latest'
        # A new release may have no host that passes DEEPSEEK_ROUTING yet,
        # which fails the request (404), so fall back to a known-good version.
        args[:fallback_models] ||= ['deepseek/deepseek-v4-pro-0813']
        # V4 Pro's levels are low, high and max. DeepSeek's API maps the
        # medium default to high, but other hosts may not, so ask for high.
        args[:reasoning] ||= { effort: 'high' }
        args[:routing] ||= DEEPSEEK_ROUTING
      when :gemini
        args[:model] ||= '~google/gemini-pro-latest'
      when :openai
        args[:model] ||= '~openai/gpt-sol-latest'
        args[:api_key] ||= ENV['OPEN_ROUTER_OPENAI_API_KEY'] || ENV.fetch('OPEN_ROUTER_API_KEY', nil)
      end

      OpenRouter.new(**args)
    end
  end
end
