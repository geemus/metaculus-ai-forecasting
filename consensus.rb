#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'lib/script_helpers'

FORECASTERS = Provider::FORECASTERS

post_id = ARGV[0] || raise('post id argument is required')

question = fetch_question(post_id)
exit if should_skip_forecast?(question, post_id)

@research_output = load_research(post_id, strip_tags: 'research_summary')
@revised_forecasts = load_forecasts(post_id, type: 'revision')
@mechanical_baseline = mechanical_baseline(question, @revised_forecasts)
# The pool is what gets submitted. The LLM consensus still runs and is
# recorded, unsubmitted, so retros can keep testing whether its edits to the
# pool gain score; it is submitted only when there is no pool.
pool = PooledForecast.build(question, @revised_forecasts)

retries_remaining = 3
submitted = false
last_error = nil
consensus = nil

begin
  provider = :deepseek
  Formatador.display "\n[bold][green]# Superforecaster: Summarizing Consensus(#{post_id})…[/] "
  consensus = begin
    consensus_json = cache(post_id, 'forecasts/consensus.json') do
      llm = Provider.new(provider, system: CONSENSUS_SYSTEM_PROMPT)
      consensus_prompt = consensus_prompt_with_type(llm, question, FORECAST_CONSENSUS_PROMPT_TEMPLATE)
      cache_write(post_id, 'inputs/consensus.md', consensus_prompt)
      response = llm.eval({ role: 'user', content: consensus_prompt })
      cache_write(post_id, 'outputs/consensus.md', response.content)
      response.stamp_prompt_version!.to_json
    end
    Response.new(provider, json: consensus_json)
  rescue StandardError => e
    # On the last attempt, the pool goes in without the shadow consensus.
    raise unless pool && retries_remaining == 1

    warn "WARNING: consensus failed, submitting the pool without it: #{e.class}: #{e.message}"
    nil
  end
  puts consensus.content if consensus

  submission = pool || consensus
  Formatador.display_line("[bold][green]# Submitting #{pool ? "the pool of #{pool.providers.join(', ')}" : 'the LLM consensus (no pool)'}[/]")
  question.submit(submission, comment_text: CommentBuilder.build_pipeline_comment(post_id, question, consensus, @revised_forecasts,
                                                                                  submission: submission))

  submitted = true
rescue StandardError => e
  last_error = "#{e.class}: #{e.message}"
  # The class and backtrace are what make a CI failure diagnosable: a bare
  # message like "undefined method '-' for nil" doesn't say where it came from.
  puts "#{e.class}: #{e.message}"
  puts(e.backtrace&.first(10)&.map { |line| "  #{line}" })
  puts "! Retries remaining: #{retries_remaining - 1}"
  cache_delete(post_id, 'forecasts/consensus.json')
  retry if (retries_remaining -= 1).positive?
end

# Durable record of this run for later analysis (CI uploads it to S3). It runs
# outside the retry block above, so nothing here can trigger a resubmission.
if submitted
  begin
    original_forecasts = begin
      load_forecasts(post_id, type: 'forecast')
    rescue StandardError => e
      warn "WARNING: original forecasts unavailable for run record: #{e.message}"
      []
    end
    key = RunRecord.save(post_id: post_id, question: question, consensus: consensus, pool: pool,
                         submitted_from: pool ? 'pool' : 'consensus',
                         forecasts: original_forecasts, revisions: @revised_forecasts,
                         mechanical_baseline: @mechanical_baseline)
    Formatador.display_line("[green]# Run record: #{key}[/]") if key
  rescue StandardError => e
    warn "WARNING: failed to record run: #{e.class}: #{e.message}"
  end
else
  # Every consensus attempt failed, so nothing was submitted. Record the
  # failure here, where the error is known, then fail the job so the run
  # shows red in CI. CI's record_failure job skips a consensus-only failure
  # so the run is not recorded twice.
  key = RunRecord.save_failure(post_id: post_id, failed_stages: ['consensus'], error: last_error, question: question)
  Formatador.display_line("[red]# Run record (failed): #{key}[/]") if key
  abort "ERROR: consensus failed after all retries; nothing was submitted (#{last_error})"
end
