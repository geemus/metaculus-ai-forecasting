# frozen_string_literal: true

require_relative 'test_helper'

class TestPrompts < Minitest::Test
  def build_question(type:, scaling: {}, options: nil, units: nil)
    Metaculus::Question.new(data: {
                              'created_at' => '2025-01-01T00:00:00Z',
                              'question' => {
                                'type' => type,
                                'scaling' => scaling,
                                'options' => options,
                                'unit' => units
                              }
                            })
  end

  # ─── feasibility_check_prompt: bound enumeration ────────────────────────────

  def test_binary_lists_probability_range
    prompt = feasibility_check_prompt(build_question(type: 'binary'))
    assert_includes prompt, 'Probability range: 0%–100%'
  end

  def test_numeric_closed_bounds_marked_closed
    q = build_question(
      type: 'numeric',
      scaling: { 'range_min' => 0, 'range_max' => 100,
                 'open_lower_bound' => false, 'open_upper_bound' => false },
      units: 'votes'
    )
    prompt = feasibility_check_prompt(q)
    assert_includes prompt, 'Lower bound: 0 votes (closed'
    assert_includes prompt, 'Upper bound: 100 votes (closed'
  end

  def test_numeric_open_bounds_marked_open
    q = build_question(
      type: 'numeric',
      scaling: { 'range_min' => 0, 'range_max' => 100,
                 'open_lower_bound' => true, 'open_upper_bound' => true }
    )
    prompt = feasibility_check_prompt(q)
    assert_includes prompt, 'Lower bound: 0 (open'
    assert_includes prompt, 'Upper bound: 100 (open'
  end

  def test_discrete_bounds_are_listed
    q = build_question(type: 'discrete', scaling: { 'nominal_min' => 0, 'nominal_max' => 10 })
    prompt = feasibility_check_prompt(q)
    assert_includes prompt, 'Lower bound: 0'
    assert_includes prompt, 'Upper bound: 10'
  end

  def test_numeric_without_scaling_falls_back_to_generic_line
    prompt = feasibility_check_prompt(build_question(type: 'numeric'))
    assert_includes prompt, 'No question-specific bounds were supplied'
  end

  def test_multiple_choice_lists_sum_constraint_and_options
    prompt = feasibility_check_prompt(build_question(type: 'multiple_choice', options: %w[A B C]))
    assert_includes prompt, 'must sum to 100%'
    assert_includes prompt, 'Options: A, B, C.'
  end

  def test_prompt_requires_structured_block
    prompt = feasibility_check_prompt(build_question(type: 'binary'))
    assert_includes prompt, '<feasibility_check>'
    assert_includes prompt, '</feasibility_check>'
    assert_includes prompt, 'Verdict: SATISFIED | VIOLATION'
    refute_includes prompt, '{{BOUNDS}}'
  end

  # ─── integration: both builders append the check ────────────────────────────

  def test_forecast_prompt_includes_feasibility_check
    @research_output = 'research summary'
    q = build_question(type: 'numeric', scaling: { 'range_min' => 0, 'range_max' => 100 })
    prompt = prompt_with_type(nil, q, SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'Hard Bounds Check'
    assert_includes prompt, '<feasibility_check>'
  end

  # 0–100% is a binary question's only bound, and every binary forecast
  # answered the check with a trivial SATISFIED, so it is left out.
  def test_binary_prompts_skip_feasibility_check
    @research_output = 'research summary'
    @revised_forecasts = []
    @mechanical_baseline = nil
    q = build_question(type: 'binary')
    [prompt_with_type(nil, q, SHARED_FORECAST_PROMPT_TEMPLATE),
     consensus_prompt_with_type(nil, q, FORECAST_CONSENSUS_PROMPT_TEMPLATE)].each do |prompt|
      refute_includes prompt, 'Hard Bounds Check'
      refute_includes prompt, '<feasibility_check>'
    end
  end

  def test_consensus_prompt_includes_feasibility_check
    @research_output = 'research summary'
    @revised_forecasts = []
    @mechanical_baseline = nil
    q = build_question(type: 'numeric', scaling: { 'range_min' => 0, 'range_max' => 100 })
    prompt = consensus_prompt_with_type(nil, q, FORECAST_CONSENSUS_PROMPT_TEMPLATE)
    assert_includes prompt, 'Hard Bounds Check'
    assert_includes prompt, '<feasibility_check>'
  end

  # ─── numeric baseline guidance: scale-relative, no fixed threshold ─────────

  def test_numeric_prompt_requires_latest_observed_value_and_date
    assert_includes NUMERIC_FORECAST_PROMPT, 'latest observed value'
    assert_includes NUMERIC_FORECAST_PROMPT, 'as-of date'
  end

  def test_numeric_prompt_requires_stated_deviation_and_direction
    assert_includes NUMERIC_FORECAST_PROMPT, 'as a percentage and in which direction'
  end

  def test_numeric_prompt_judges_deviation_against_quantity_scale
    assert_includes NUMERIC_FORECAST_PROMPT, "the quantity's own scale"
    assert_includes NUMERIC_FORECAST_PROMPT, 'recent movement and its cadence'
  end

  # P50 moves with the series' own signed drift and with scheduled changes that
  # will probably happen; only less likely events are confined to the tails.
  def test_numeric_prompt_moves_median_by_signed_drift_and_likely_scheduled_changes
    assert_includes NUMERIC_FORECAST_PROMPT, "Move P50 off the baseline by the drift the series' own dated observations show"
    assert_includes NUMERIC_FORECAST_PROMPT, 'a declining series extrapolates down'
    assert_includes NUMERIC_FORECAST_PROMPT, 'any scheduled change more likely than not to take effect before resolution'
    assert_includes NUMERIC_FORECAST_PROMPT, 'A less likely event belongs in the tail on its side, weighted by its probability'
  end

  # A hard percentage here would be anchored on and would collapse the
  # scale-relative judgement into a pass/fail, so the prompt deliberately
  # carries no numeric cut-off.
  def test_numeric_prompt_states_no_fixed_deviation_threshold
    refute_match(/\b\d+(\.\d+)?\s*%/, NUMERIC_FORECAST_PROMPT)
    refute_match(/more than\s*\d/i, NUMERIC_FORECAST_PROMPT)
  end

  def test_forecast_prompt_carries_numeric_baseline_guidance
    @research_output = 'research summary'
    q = build_question(type: 'numeric', scaling: { 'range_min' => 0, 'range_max' => 100 })
    prompt = prompt_with_type(nil, q, SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'latest observed value'
    assert_includes prompt, 'more likely than not to take effect before resolution'
  end

  def test_consensus_prompt_carries_numeric_baseline_guidance
    @research_output = 'research summary'
    @revised_forecasts = []
    @mechanical_baseline = nil
    q = build_question(type: 'numeric', scaling: { 'range_min' => 0, 'range_max' => 100 })
    prompt = consensus_prompt_with_type(nil, q, FORECAST_CONSENSUS_PROMPT_TEMPLATE)
    assert_includes prompt, 'latest observed value'
    assert_includes prompt, 'more likely than not to take effect before resolution'
  end

  # ─── multiple-choice favorite-bias check ───────────────────────────────────

  MC_OPTIONS = %w[A B C].freeze

  def test_multiple_choice_prompt_asks_how_the_favorite_loses
    prompt = multiple_choice_forecast_prompt(build_question(type: 'multiple_choice', options: MC_OPTIONS))
    assert_includes prompt, 'Name the favorite and one dated path by which it loses'
    assert_includes prompt, 'how often leaders in this kind of field lose over a similar horizon'
  end

  # Same rationale as the numeric prompt: a fixed percentage cap gets anchored
  # on and collapses the scale-relative judgement into a pass/fail, so the
  # favorite check deliberately carries no numeric ceiling.
  def test_multiple_choice_prompt_states_no_fixed_probability_cap
    prompt = multiple_choice_forecast_prompt(build_question(type: 'multiple_choice', options: MC_OPTIONS))
    refute_match(/\d+\s*[-–]\s*\d+\s*%/, prompt)
    refute_match(/above\s*\d/i, prompt)
  end

  def test_forecast_prompt_carries_multiple_choice_favorite_check
    @research_output = 'research summary'
    q = build_question(type: 'multiple_choice', options: MC_OPTIONS)
    prompt = prompt_with_type(nil, q, SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'Name the favorite and one dated path by which it loses'
  end

  def test_consensus_prompt_carries_multiple_choice_favorite_check
    @research_output = 'research summary'
    @revised_forecasts = []
    @mechanical_baseline = nil
    q = build_question(type: 'multiple_choice', options: MC_OPTIONS)
    prompt = consensus_prompt_with_type(nil, q, FORECAST_CONSENSUS_PROMPT_TEMPLATE)
    assert_includes prompt, 'Name the favorite and one dated path by which it loses'
  end

  # ─── binary base rate vs status quo ────────────────────────────────────────

  def test_superforecaster_prompt_keeps_base_rate_floor
    assert_includes SUPERFORECASTER_SYSTEM_PROMPT, 'even when the current state is "no."'
    assert_includes SUPERFORECASTER_SYSTEM_PROMPT, 'never, by itself, a reason to forecast below it'
  end

  # Forecasts fell well below measured rates by subtracting one risk several
  # times and by treating a probabilistic outlook as certain.
  def test_superforecaster_prompt_adjusts_once_per_cause
    assert_includes SUPERFORECASTER_SYSTEM_PROMPT, 'Adjust once per underlying cause'
    assert_includes SUPERFORECASTER_SYSTEM_PROMPT, 'A probabilistic outlook enters as a weighted average'
  end

  # ─── no confidence rating ──────────────────────────────────────────────────

  # Stated confidence stayed in a narrow band whatever the outcome (MiniBench:
  # 65-89, correlation 0.14 with score), so it was dropped.
  def test_forecasters_are_not_asked_for_a_confidence_rating
    [SUPERFORECASTER_SYSTEM_PROMPT, CONSENSUS_SYSTEM_PROMPT, File.read('./lib/prompt_templates/forecast_delphi.erb')].each do |prompt|
      refute_match(/confidence/i, prompt)
    end
  end

  # ─── announced-action questions ────────────────────────────────────────────

  def test_shared_prompt_anchors_announced_actions_on_actor_record
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'binary'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, '**Announced-action questions**'
    assert_includes prompt, 'an announcement is evidence of intent, not of completion'
    assert_includes prompt, 'It cuts both ways'
    assert_includes prompt, 'the remaining time carries the whole chance of completion'
    assert_includes prompt, 'a causal story for why this time is different'
    assert_includes prompt, 'A constructed or practitioner proxy does not replace that record'
    assert_includes prompt, 'Stated intent to delay is intent too, not a locked schedule'
  end

  def test_research_prompt_requests_actor_track_record_and_elapsed_window
    @forecast_prompt = 'forecast context'
    @news_output = 'news'
    prompt = RESEARCH_PROMPT_TEMPLATE.result(binding)
    assert_includes prompt, 'list its comparable past deadlines with dates'
    assert_includes prompt, 'Then state the elapsed window'
    assert_includes prompt, 'Label statements of intent as intent'
  end

  def test_shared_prompt_quantifies_status_quo_prior_as_base_rate
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'binary'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'Express that "no change" prior as a number'
    assert_includes prompt, 'That frequency is your base rate.'
  end

  # The base rate is requested once, in decomposition step 1; the snapshot asks
  # only for the status quo, so the two stay separate without a duplicate.
  def test_situation_snapshot_separates_base_rate_from_status_quo
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'binary'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'commit to the outside-view probability'
    assert_includes prompt, '- The status-quo outcome if nothing changed.'
    refute_includes prompt, 'The reference-class base rate, stated as a probability'
  end

  # ─── research provenance: retrieval timestamp ──────────────────────────────

  def test_with_research_meta_stamps_retrieval_time
    stamped = with_research_meta("### 1. Base Rate\nbody", at: Time.parse('2026-10-05T14:12:03Z'))
    assert stamped.start_with?("<research_meta>\nresearched_at: 2026-10-05T14:12:03Z\n</research_meta>"), stamped[0, 120]
    assert stamped.end_with?("### 1. Base Rate\nbody")
  end

  def test_research_meta_survives_into_forecaster_prompt
    @research_output = with_research_meta('brief body', at: Time.parse('2026-10-05T14:12:03Z'))
    prompt = prompt_with_type(nil, build_question(type: 'binary'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, '<research_meta>'
    assert_includes prompt, 'researched_at: 2026-10-05T14:12:03Z'
  end

  def test_forecaster_prompt_weighs_stale_indicators
    @research_output = 'brief body'
    prompt = prompt_with_type(nil, build_question(type: 'binary'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'weaker evidence than one observed recently'
  end

  def test_research_prompt_requires_dated_trend
    @forecast_prompt = 'forecast context'
    @news_output = 'news'
    prompt = RESEARCH_PROMPT_TEMPLATE.result(binding)
    assert_includes prompt, 'second, earlier dated observation'
    assert_includes prompt, 'undetermined'
    assert_includes prompt, 'as-of dates and direction'
  end

  # ─── count / cumulative-total trend and saturation ─────────────────────────

  def test_shared_prompt_asks_for_rate_trend_on_counts
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'numeric'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'accelerating, flat, decelerating, or plateauing'
    assert_includes prompt, 'undetermined, if the research gives too few dated observations'
  end

  def test_shared_prompt_guards_cumulative_totals_against_decrease
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'numeric'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'for a series that does not reset or revise, a cumulative total cannot fall'
    assert_includes prompt, 'no submitted percentile may sit below the latest observed total'
  end

  def test_shared_prompt_requires_named_saturation_mechanism
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'numeric'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'name the mechanism that would bend the curve'
    assert_includes prompt, 'extrapolating the recent rate is the default'
  end

  # ─── research brief carries no shared outcome estimate ─────────────────────

  def test_research_prompt_withholds_outcome_estimate_from_brief
    @forecast_prompt = 'forecast context'
    @news_output = 'news'
    prompt = RESEARCH_PROMPT_TEMPLATE.result(binding)
    assert_includes prompt, '### 4. Uncertainty Drivers'
    refute_includes prompt, 'Uncertainty Range'
    assert_includes prompt, 'Give no overall probability, probability range, central estimate'
    assert_includes prompt, 'Forecasters never see this summary'
  end

  def test_research_brief_sections_match_across_prompts
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'binary'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'Surprise Signals, Uncertainty Drivers'
  end

  def test_research_prompt_requests_change_magnitude_and_rate_trend
    @forecast_prompt = 'forecast context'
    @news_output = 'news'
    prompt = RESEARCH_PROMPT_TEMPLATE.result(binding)
    assert_includes prompt, 'Give the size of the change as well as its direction'
    assert_includes prompt, 'accelerating, flat, decelerating, or plateauing'
  end

  def test_research_prompt_reads_empty_recent_news_as_unsearched
    @forecast_prompt = 'forecast context'
    @news_output = 'news'
    prompt = RESEARCH_PROMPT_TEMPLATE.result(binding)
    assert_includes prompt, 'check that your Current Indicators are up to date'
    assert_includes prompt, 'not that nothing happened'
  end

  def test_research_prompt_flags_saturation_mechanisms
    @forecast_prompt = 'forecast context'
    @news_output = 'news'
    prompt = RESEARCH_PROMPT_TEMPLATE.result(binding)
    assert_includes prompt, 'saturation or control mechanism'
    assert_includes prompt, 'change per interval rather than the level alone'
  end

  # ─── de-duplication: each rule lives in one place ──────────────────────────

  def research_prompt
    @forecast_prompt = 'forecast context'
    @news_output = 'news'
    RESEARCH_PROMPT_TEMPLATE.result(binding)
  end

  # The Perplexity research agent has web_search, finance_search, and
  # fetch_url only, so the research prompt must not advertise a calculator.
  def test_research_prompt_does_not_advertise_missing_calculator_tool
    refute_includes research_prompt, 'calculate'
  end

  def test_researcher_uses_one_stale_label_format
    refute_includes RESEARCHER_SYSTEM_PROMPT, '{Stale: Projection issued'
    refute_includes RESEARCHER_SYSTEM_PROMPT, 'Data Freshness'
    assert_includes research_prompt, '{Stale: Last observation YYYY-MM-DD'
    assert_includes research_prompt, 'not the publication date'
  end

  # Nothing parses the Verdict line, so the prompt must not claim otherwise.
  def test_feasibility_prompt_makes_no_parser_claim
    refute_includes FEASIBILITY_CHECK_PROMPT, 'parser'
  end

  def test_feasibility_check_lives_only_in_user_prompt
    refute_includes SUPERFORECASTER_SYSTEM_PROMPT, 'feasibility_check'
    refute_includes CONSENSUS_SYSTEM_PROMPT, 'feasibility_check'
  end

  def test_multiple_choice_range_rule_lives_in_bounds_check
    q = build_question(type: 'multiple_choice', options: MC_OPTIONS)
    assert_includes feasibility_check_prompt(q), 'between 0.1% and 99.9%'
    refute_includes multiple_choice_forecast_prompt(q), '0.1%'
  end

  def test_numeric_anchor_guidance_lives_only_in_numeric_prompt
    refute_includes SUPERFORECASTER_SYSTEM_PROMPT, 'mean-reverting'
    assert_includes NUMERIC_FORECAST_PROMPT, 'mean-reverting ratio'
  end

  def test_strongest_case_against_is_a_single_step
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'binary'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'Strongest case against'
    refute_includes prompt, 'Alternative Scenario'
    refute_includes prompt, 'came in unfavorably'
    refute_includes SUPERFORECASTER_SYSTEM_PROMPT, 'strongest argument against'
  end

  def test_shared_prompt_does_not_ask_to_ignore_evidence_already_shown
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'binary'), SHARED_FORECAST_PROMPT_TEMPLATE)
    refute_includes prompt, 'before reading any question-specific evidence'
  end

  def test_consensus_rules_not_repeated_between_system_and_template
    refute_includes CONSENSUS_SYSTEM_PROMPT, 'mechanical aggregate'
    refute_includes File.read('./lib/prompt_templates/forecast_consensus.erb'), 'Work only from the forecasts'
    @revised_forecasts = []
    @mechanical_baseline = nil
    prompt = consensus_prompt_with_type(nil, build_question(type: 'binary'), FORECAST_CONSENSUS_PROMPT_TEMPLATE)
    assert_includes prompt, 'never averaged into the consensus'
  end

  # ─── retro sees every prompt ───────────────────────────────────────────────

  def test_retro_prompt_bundle_includes_every_pipeline_prompt
    bundle = pipeline_prompts_for_retro
    %w[research.erb shared_forecast.erb _situation_snapshot.erb forecast_delphi.erb forecast_consensus.erb
       RESEARCHER_SYSTEM_PROMPT SUPERFORECASTER_SYSTEM_PROMPT CONSENSUS_SYSTEM_PROMPT FEASIBILITY_CHECK_PROMPT
       BINARY_FORECAST_PROMPT NUMERIC_FORECAST_PROMPT multiple_choice_forecast_prompt].each do |name|
      assert_includes bundle, name
    end
    assert_includes bundle, 'Name the favorite and one dated path by which it loses'
  end

  # The parser warning is stated once, in FORMAT_REINFORCEMENT, which is
  # appended after every type-specific output instruction.
  def test_parser_warning_lives_only_in_format_reinforcement
    mc = multiple_choice_forecast_prompt(build_question(type: 'multiple_choice', options: MC_OPTIONS))
    [BINARY_FORECAST_PROMPT, NUMERIC_FORECAST_PROMPT, mc].each { |prompt| refute_includes prompt, 'parser' }
    assert_includes FORMAT_REINFORCEMENT, 'percent sign or unit'
    @research_output = 'research summary'
    %w[binary numeric multiple_choice].each do |type|
      prompt = prompt_with_type(nil, build_question(type: type, options: MC_OPTIONS), SHARED_FORECAST_PROMPT_TEMPLATE)
      assert_equal 1, prompt.scan('automated parser').size, type
    end
  end

  # ─── objective blocks: one terminal goal, ranked tie-breakers ──────────────

  def test_forecaster_and_consensus_prompts_state_scoring_objective
    [SUPERFORECASTER_SYSTEM_PROMPT, CONSENSUS_SYSTEM_PROMPT].each do |prompt|
      assert_includes prompt, '# Objective'
      assert_includes prompt, 'proper log scoring rule'
      assert_includes prompt, 'not evidence about it'
      assert_includes prompt, 'how Metaculus will resolve the question under its written criteria'
    end
    assert_includes SUPERFORECASTER_SYSTEM_PROMPT, "weigh others' reasoning, not their headcount"
    assert_includes CONSENSUS_SYSTEM_PROMPT, 'so your view is not counted twice'
  end

  def test_researcher_prompt_states_scout_objective
    assert_includes RESEARCHER_SYSTEM_PROMPT, '# Objective'
    assert_includes RESEARCHER_SYSTEM_PROMPT, 'You are a scout, not an advocate'
    assert_includes RESEARCHER_SYSTEM_PROMPT, 'an absence you checked is evidence'
    assert_includes RESEARCHER_SYSTEM_PROMPT, 'is a hard constraint, not a priority to trade off'
  end

  # ─── symmetric low-base-rate handling ──────────────────────────────────────

  def test_low_base_rate_guidance_is_symmetric
    assert_includes RESEARCHER_SYSTEM_PROMPT, 'and one to the factors that make it typical of it'
    refute_includes RESEARCHER_SYSTEM_PROMPT, 'reasons this time could be different from the reference class'
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'binary'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'give this step extra scrutiny, not extra weight'
    refute_includes prompt, 'the cost of underestimating a rare event'
  end

  def test_strongest_case_gap_fits_numeric_questions
    @research_output = 'research summary'
    prompt = prompt_with_type(nil, build_question(type: 'numeric'), SHARED_FORECAST_PROMPT_TEMPLATE)
    assert_includes prompt, 'a P50 outside your own 25th–75th percentile range'
  end

  # ─── empirical corrections are labelled as such ────────────────────────────

  def test_empirical_corrections_are_labelled
    assert_includes NUMERIC_FORECAST_PROMPT, 'an empirical correction from tournament feedback'
    assert_includes File.read('./lib/prompt_templates/shared_forecast.erb'), 'an empirical correction from tournament feedback'
    assert_includes SUPERFORECASTER_SYSTEM_PROMPT, 'an empirical correction from tournament feedback'
  end

  # ─── run date: one label and clock across research and forecast ────────────

  def test_research_and_forecast_prompts_share_run_date
    @forecast_prompt = 'forecast context'
    @news_output = 'news'
    research = RESEARCH_PROMPT_TEMPLATE.result(binding)
    metadata = build_question(type: 'binary').metadata_content
    line = "#{Metaculus::RUN_DATE_LABEL}: #{Metaculus.run_date}"
    assert_includes research, line
    assert_includes metadata, line
    refute_includes research, "Today's date"
    refute_includes metadata, 'Current Date'
  end

  def test_run_date_is_utc
    assert_equal 'November 22, 2026', Metaculus.run_date(Time.new(2026, 11, 21, 20, 0, 0, '-08:00'))
  end

  def test_research_summary_declared_a_record_not_advice
    @forecast_prompt = 'forecast context'
    @news_output = 'news'
    prompt = RESEARCH_PROMPT_TEMPLATE.result(binding)
    assert_includes prompt, 'a record for later calibration review of the research stage, not advice to them'
  end
end
