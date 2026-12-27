#!/usr/bin/env ruby
# frozen_string_literal: true

require 'optparse'

require_relative 'lib/script_helpers'
require_relative 'lib/run_store_reader'
require_relative 'lib/run_store_sync'
require_relative 'lib/scoring'
require_relative 'lib/retro_data'

# Usage: ruby tournament_retro.rb [--[no-]sync] [--bucket NAME] <tournament_id>
#
# Questions forecast since run records existed are read from a local copy of
# the run store (RUN_STORE_DIR, default tmp/run_store), which carries every
# stage's full output; the rest fall back to the Metaculus pipeline comment.
# The store is synced from S3 first when a bucket is known (lib/run_store_sync.rb).

options = { sync: nil, bucket: nil }
OptionParser.new do |opts|
  opts.banner = 'Usage: ruby tournament_retro.rb [options] <tournament_id>'
  opts.on('--[no-]sync', 'aws s3 sync the run store first (default: when a bucket is known)') { |v| options[:sync] = v }
  opts.on('--bucket NAME', 'Bucket to sync from (default: RUN_STORE_BUCKET, then the repo variable via gh)') { |b| options[:bucket] = b }
end.parse!

tournament_id = ARGV[0] || raise('tournament id argument is required')
reader = RunStoreReader.new
RunStoreSync.run(store: reader.store, sync: options[:sync], bucket: options[:bucket])

questions = Metaculus.list_closed_tournament_posts(
  tournament_id, forecaster_id: ENV.fetch('METACULUS_BOT_ID', nil), statuses: %w[resolved], with_cp: true
).filter_map { |post| Metaculus::Question.new(data: post) if post['question'] }

# Coverage is printed outside the LLM retro so it is always visible: missed
# questions score nothing, and skipped scheduled runs otherwise go unnoticed.
coverage = Coverage.compute(
  Metaculus.list_closed_tournament_posts(tournament_id),
  Metaculus.list_closed_tournament_posts(tournament_id, forecaster_id: ENV.fetch('METACULUS_BOT_ID', nil)).map { |p| p['id'] }
)
Formatador.display_line(Coverage.report(coverage, tournament_id))
unresolved_ids = Coverage.unresolved_ids(Metaculus.list_closed_tournament_posts(tournament_id, statuses: %w[open closed]))
unresolved_report = Coverage.unresolved_report(unresolved_ids, tournament_id)
Formatador.display_line(unresolved_report) if unresolved_report

# Deterministic scores for every question with a run record, scored against
# the resolution in the live post (same shape as a resolution record).
runs = questions.to_h { |q| [q.post_id, reader.latest_run(q.post_id)] }.compact
question_scores = questions.to_h do |q|
  run = runs[q.post_id]
  [q.post_id, run && Scoring.question_scores(run, ResolutionRecord.build(q.data))]
end.compact
score_summary = Scoring.summary(question_scores.values)
score_report = Scoring.report(score_summary)
excerpt_reasons = Scoring.select_for_excerpts(question_scores.values)
Formatador.display_line("\n[bold]# Run records: #{runs.length} of #{questions.length} resolved questions " \
                        "(store: #{reader.store.root})[/]")
puts score_report if question_scores.any?

# Extract full XML elements including attributes (for self-closing-like
# elements like <forecaster provider="..." ...>content</forecaster>)
def extract_full_elements(text, tag)
  text.scan(%r{<#{tag}[^>]*>[\s\S]*?</#{tag}>}).map(&:strip)
end

data = []
prompt_versions = []
missing_reasons = Hash.new(0)
questions.reject! { |q| q.spot_peer_score.nil? }
questions.sort_by!(&:spot_peer_score)
questions.reverse!
excerpts = []
questions.each do |q|
  if (run = runs[q.post_id])
    prompt_versions << (run['prompt_version'] || 'unknown')
    reasons = excerpt_reasons[q.post_id]
    excerpts << RetroData.excerpt(run, reasons) if reasons
    data << <<~QUESTION
      <forecast source="run_record">
        <id>#{q.post_id}</id>
        <title>#{q.title}</title>
        <type>#{q.type}</type>
        <prompt_version>#{prompt_versions.last}</prompt_version>
        <spot_peer_score>#{q.spot_peer_score.round}</spot_peer_score>
        <resolution>#{q.resolution}</resolution>
        <my_prediction>#{q.my_prediction}</my_prediction>
        <error>#{q.error_summary}</error>
        <comment>
      #{RetroData.record_tags(run, question_scores[q.post_id])}
        </comment>
      </forecast>
    QUESTION
    next
  end

  comment_text = q.my_comment
  missing = comment_text.start_with?('Comments unavailable')
  missing_reasons[comment_text] += 1 if missing

  # Extract structured sub-tags from pipeline comments
  research_summary = extract_xml(comment_text, 'research_summary').first
  consensus_analysis = extract_xml(comment_text, 'consensus_analysis').first
  forecasters = extract_full_elements(comment_text, 'forecaster')
  final_forecast = extract_xml(comment_text, 'probability', 'percentiles', 'probabilities').first
  prompt_version_element = extract_full_elements(comment_text, 'prompt_version').first
  prompt_versions << (missing ? PromptVersion::NO_COMMENT : PromptVersion.from_comment(comment_text))

  # Build structured comment section
  comment_tags = []
  comment_tags << "<research_summary>#{research_summary}</research_summary>" if research_summary
  forecasters.each { |f| comment_tags << "  #{f}" }
  comment_tags << "<consensus_analysis>#{consensus_analysis}</consensus_analysis>" if consensus_analysis
  comment_tags << "<final_forecast>#{final_forecast}</final_forecast>" if final_forecast
  comment_tags << prompt_version_element if prompt_version_element
  # Fallback: include raw comment for non-pipeline questions or when no tags match
  comment_tags << "<raw_comment>#{comment_text}</raw_comment>" if comment_tags.empty? && !comment_text.empty?

  data << <<~QUESTION
    <forecast source="comment">
      <id>#{q.post_id}</id>
      <title>#{q.title}</title>
      <type>#{q.type}</type>
      <prompt_version>#{prompt_versions.last}</prompt_version>
      <spot_peer_score>#{q.spot_peer_score.round}</spot_peer_score>
      <resolution>#{q.resolution}</resolution>
      <my_prediction>#{q.my_prediction}</my_prediction>
      <error>#{q.error_summary}</error>
      <comment>
    #{comment_tags.join("\n")}
      </comment>
    </forecast>
  QUESTION
end

Formatador.display "\n[bold][green]# Retro: Reviewing Scores(#{tournament_id})…[/] "

# Questions with run records don't need comments, so only the rest count.
missing_comments = missing_reasons.values.sum
if missing_comments.positive?
  warn "WARNING: comment data missing for #{missing_comments}/#{data.length} questions (no run record either)"
  missing_reasons.each { |reason, n| warn "  #{n} × #{reason}" }
end
# Without comments the retro cannot attribute errors to stages or prompt
# versions, so stop rather than pay for an outcome-only analysis that looks
# like a full one. RETRO_ALLOW_MISSING_COMMENTS=1 runs it anyway.
if data.any? && missing_comments * 2 > data.length && !ENV['RETRO_ALLOW_MISSING_COMMENTS']
  hint = if unresolved_ids.any?
           "#{unresolved_ids.length} question(s) are still unresolved, so comments are likely hidden " \
             'until the tournament resolves; rerun then'
         else
           'fix comment fetching'
         end
  abort "ERROR: most comments are missing; #{hint}, or set RETRO_ALLOW_MISSING_COMMENTS=1 to run anyway"
end

forecaster_count = Provider::FORECASTERS.length
forecaster_names = Provider::FORECASTERS.join(', ')
comment_coverage = if data.empty? || missing_comments * 2 <= data.length
                     ''
                   else
                     <<~COVERAGE
                       ## Comment Data Coverage

                       Structured comment data is missing for #{missing_comments} of #{data.length} questions. With that little forecaster-level data, skip the provider, Delphi-revision, meta-forecaster, and research-quality analyses entirely and say so in one line — do not infer them from outcome patterns. Spend the analysis on the outcome data instead.
                     COVERAGE
                   end

computed_scores = if question_scores.empty?
                    ''
                  else
                    <<~SCORES
                      ## Computed Scores

                      These numbers are computed deterministically in Ruby (lib/scoring.rb) for the #{question_scores.length} questions with run records. Use them as the facts of the analysis rather than estimating patterns yourself, and cite them.

                      Each stage's forecast is scored as if it had been submitted, with Metaculus's spot baseline score: 0 is a uniform forecast and higher is better (binary and multiple choice: 100 · ln(N · p) / ln(N), with p the probability on the outcome; numeric and discrete: 100 · ln(pmf / baseline) / 2). `forecast:<provider>` is each forecaster's first forecast, `revision:<provider>` its Delphi revision, `pool_original` and `pool` the mechanical pool of the first forecasts and the revisions (the pool is the baseline shown to consensus), `consensus` the LLM consensus's own output, `submitted` what Metaculus received (the pool from run record schema 3, when the consensus became an unsubmitted comparison; the consensus before), and `community` the community aggregate at forecast time when Metaculus showed it to the bot.

                      #{score_report}
                    SCORES
                  end

full_reasoning = if excerpts.empty?
                   ''
                 else
                   <<~EXCERPTS
                     ## Full Reasoning for Selected Questions

                     For these questions, chosen by rule (the #{Scoring::WORST_MISSES} lowest submitted scores, a forecaster beating the submitted forecast by #{Scoring::OVERRIDE_MARGIN.round} points or more, and revisions that moved a forecast by #{Scoring::LARGE_MOVE} or more), here is the full research brief and every stage's response, each capped in length. Use them to find the cause of an error, not only its pattern.

                     #{excerpts.join("\n\n")}
                   EXCERPTS
                 end

provider = :anthropic
llm = Provider.new(provider, system: '')

retro_prompt = <<~RETRO_PROMPT
  These forecasts were generated by an automated multi-stage forecasting pipeline: News → Research → #{forecaster_count} independent Forecasters → Delphi Revise (each sees peers' estimates) → mechanical pool of the revisions, which is submitted. An LLM consensus (meta-forecaster) also runs on the revisions; before run record schema 3 it was submitted, and since then it is recorded and scored for comparison only.

  ## Comment Data Structure

  Each `<forecast>` has a `source`: `run_record` (built from the pipeline's own stored output: complete, never truncated, with computed scores) or `comment` (parsed from the Metaculus pipeline comment, capped at 10,000 characters and sometimes missing). Both use the structure below. Run-record forecasts add `score` and `pre_revision_score` attributes to each `<forecaster>`, and a `<stage_scores>` element (submitted, consensus, pool, pool_original and, when available, community), all Metaculus spot baseline scores as described under Computed Scores.

  Pipeline-generated questions include structured XML in their comments:
  - `<research_summary>` — The research phase's executive summary, including the researcher's overall outcome range. Forecasters never see it (their brief gives evidence and drivers only), so its distance from the final forecast measures how far they moved from the researcher's view.
  - `<forecaster>` — Per-provider forecast with attributes:
    - `provider` — Forecaster slot (#{forecaster_names})
    - `model` — The exact model that produced the final forecast (absent on older comments). Slots track the latest model in a family, so the model can change within a tournament; compare performance by model as well as by provider.
    - `host` — The upstream host that served the model (absent on older comments). A slot may fall back from its primary host to a third-party one; check whether fallback-served forecasts perform differently.
    - `value` — Final (post-revision) forecast value
    - `pre_revision` — Forecast value BEFORE the Delphi revise stage (enables measuring herding vs. refinement)
    - Content: Key argument summary
  - `<consensus_analysis>` — The meta-forecaster's synthesis reasoning
  - `<final_forecast>` — The submitted forecast value (the pool, or on older questions the consensus)
  - `<prompt_version>` — Prompt version per stage (research, forecast, revision, consensus); see Prompt Versions below
  - `<raw_comment>` — Fallback for questions without pipeline-structured comments

  Questions without pipeline comments use `<raw_comment>` only — analyze these using score/prediction patterns.

  ## Outcome Fields

  - `<my_prediction>` — the submitted forecast (binary: P(Yes); numeric/discrete: P50; multiple choice: all options)
  - `<error>` — computed from the outcome. Binary: which side of 50% the forecast fell relative to the resolution, the gap in points, and Brier score. Numeric/discrete: P10/P50/P90, the P50 error, and the forecast percentile at which the resolution landed — peer score depends on the density there, so a small P50 error can still score badly when the distribution is narrow. Multiple choice: probability and rank of the correct option, and Brier score.

  #{comment_coverage}
  #{computed_scores}
  #{PromptVersion.retro_section(prompt_versions)}
  ## Pipeline Prompts (verbatim)

  These are every prompt the pipeline sends, labelled by file or constant. They already carry many rules: check here before recommending anything, and quote from here when you do.

  #{pipeline_prompts_for_retro}
  ## Forecast Data

  <forecasts>
  #{data.join.strip}
  </forecasts>
  #{full_reasoning}

  ## Analysis

  Review this data thoroughly to improve the pipeline:
    - identify commonalities among the lowest and highest scores
    - analyze error patterns: direction (over/under confident), magnitude, and question-type trends — including whether extreme probabilities (near 0% or 100%) are well calibrated
    - where structured comment data is available: evaluate forecaster-level performance by provider — do certain providers consistently outperform? Is the Delphi revision stage causing herding (convergence toward median without accuracy gain, visible in pre_revision vs. value) or productive refinement (movement toward resolution)?
    - evaluate, per question type, whether consensus edits relative to the pool gained or lost score (cite consensus vs pool), and whether forecaster reasoning revealed flawed assumptions or missing base rates
    - assess research quality by comparing `<research_summary>` content against question outcomes — are there recurring research gaps?
    - identify which question types the pipeline performs best/worst on and hypothesize why (prompt fit, inherent difficulty, research quality, aggregation dynamics)
    - for each error pattern, identify which pipeline stage is the most likely source: research gaps, forecaster prompt issues, revision dynamics, or consensus synthesis failures

  ## Recommendations

  The pipeline's objective is expected log score: its prompts state that objective in an Objective block, and every other instruction is meant to be a means to it. Judge each rule by that standard. Every proposed change must state how it improves expected score, and a rule the Objective block already implies is a candidate for removal. Rules labelled as empirical corrections (from tournament feedback) are factual claims about forecaster behaviour: report whether this data still shows the bias they correct, and propose removal only if at least 3 questions ran at the current version; otherwise mark the correction "retest".

  A retro that only adds rules makes the prompts longer and more redundant each cycle, and a long list of changes drawn from one tournament mostly fits noise. Follow these rules:

  1. **Top changes (at most 3)**, ranked by expected score impact. A change may target any stage — research, forecaster, question-type, revision, or consensus prompts, or the aggregation code. For each:
     - Evidence: the question ids behind it and how many. Do not recommend a change supported by fewer than 3 questions; list such patterns under **Watch list** instead, one line each.
     - Existing coverage: quote the current prompt text that already addresses this pattern, or state that you checked the prompts above and none does. If an existing instruction covers the pattern but the forecasts show it failing, prefer rewording, strengthening, or replacing it over adding a new one.
     - Edit: the file or constant, the exact current text (or "new"), and the exact proposed text.
  2. **Remove or merge (required)**: instructions that duplicate each other, that the data gives no evidence are helping, or that the forecasts visibly ignore — proposed for deletion or merging, in the same current/proposed format. Aim for your edits, taken together, to shorten the prompts.
  3. **Watch list**: patterns seen in fewer than 3 questions, one line each with the question ids.
  4. **This retro prompt**: at most one change, under the same rules — quote the text it replaces, and prefer a removal or rewording to an addition.
RETRO_PROMPT

retro = llm.eval({ role: 'user', content: retro_prompt })
puts retro.content

# Repeat at the end so it is the last thing on screen.
Formatador.display_line(Coverage.report(coverage, tournament_id))
Formatador.display_line(unresolved_report) if unresolved_report
