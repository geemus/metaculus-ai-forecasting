# frozen_string_literal: true

require_relative 'comment_builder'
require_relative 'metaculus'
require_relative 'response'

# The retro's per-question data built from a run record (lib/run_record.rb)
# rather than the Metaculus pipeline comment. It uses the comment's element
# names and attributes, so the retro prompt describes both sources, but it is
# never truncated to the comment's 10,000 characters and it adds the computed
# stage scores (lib/scoring.rb).
#
# Questions picked by Scoring.select_for_excerpts also get a <full_reasoning>
# element: the research brief and every stage's response, each capped so the
# prompt stays within the model's context.
module RetroData
  CONSENSUS_ANALYSIS_CHARS = 2_000
  EXCERPT_RESEARCH_CHARS = 5_000
  EXCERPT_RESPONSE_CHARS = 2_500
  EXCERPT_CONSENSUS_CHARS = 3_000

  module_function

  # The comment-style tags for one question, from its run record and scores.
  def record_tags(run, scores)
    question = Metaculus::Question.new(data: run['question'])
    stages = run['stages'] || {}
    tags = []

    summary = research_response(run)&.extracted_content('research_summary')
    tags << "<research_summary>#{summary}</research_summary>" if summary && !summary.empty?

    (stages['revision'] || {}).each do |provider, entry|
      tags << "  #{forecaster_element(question, provider, entry, stages.dig('forecast', provider), scores)}"
    end

    if (consensus = response(:consensus, stages['consensus']))
      analysis = consensus.extracted_content('think') ||
                 consensus.stripped_content('think', 'probability', 'percentiles', 'probabilities')
      tags << "<consensus_analysis>#{truncate(analysis, CONSENSUS_ANALYSIS_CHARS)}</consensus_analysis>" unless analysis.to_s.strip.empty?
      final = extract_xml(consensus.content.to_s, 'probability', 'percentiles', 'probabilities').first
      tags << "<final_forecast>#{final}</final_forecast>" if final
    end

    tags << scores_element(scores) if scores
    tags << prompt_version_element(run)
    tags.join("\n")
  end

  # <full_reasoning> for a question selected by Scoring.select_for_excerpts.
  def excerpt(run, reasons)
    stages = run['stages'] || {}
    parts = [%(<full_reasoning id="#{run['post_id']}" reasons="#{CommentBuilder.xml_escape(reasons.join('; '))}">)]
    research = research_response(run)
    parts << "<research>\n#{truncate(research.content, EXCERPT_RESEARCH_CHARS)}\n</research>" if research
    %w[forecast revision].each do |stage|
      (stages[stage] || {}).each do |provider, entry|
        content = response(provider, entry)&.content
        next if content.to_s.empty?

        parts << %(<response stage="#{stage}" provider="#{provider}">\n#{truncate(content, EXCERPT_RESPONSE_CHARS)}\n</response>)
      end
    end
    consensus = response(:consensus, stages['consensus'])&.content
    parts << %(<response stage="consensus">\n#{truncate(consensus, EXCERPT_CONSENSUS_CHARS)}\n</response>) unless consensus.to_s.empty?
    parts << '</full_reasoning>'
    parts.join("\n")
  end

  def forecaster_element(question, provider, entry, original_entry, scores)
    revised = response(provider, entry)
    original = response(provider, original_entry)
    attrs = { 'provider' => provider }
    attrs['model'] = revised.data['model'] if revised.data['model']
    attrs['host'] = revised.host if revised.host
    attrs['value'] = CommentBuilder.format_forecast_value(question, revised)
    attrs['pre_revision'] = original ? CommentBuilder.format_forecast_value(question, original) : 'N/A'
    attrs['confidence'] = revised.extracted_content('confidence') || 'N/A'
    if scores
      attrs['score'] = format_score(scores.dig('stages', 'revision', provider, 'score'))
      attrs['pre_revision_score'] = format_score(scores.dig('stages', 'forecast', provider, 'score'))
    end
    rendered = attrs.map { |k, v| %(#{k}="#{CommentBuilder.xml_escape(v)}") }.join(' ')
    "<forecaster #{rendered}>\n#{CommentBuilder.xml_escape(CommentBuilder.extract_key_argument(revised))}\n</forecaster>"
  end

  def scores_element(scores)
    stages = scores['stages']
    attrs = %w[consensus pool pool_original community].filter_map do |name|
      score = stages.dig(name, 'score')
      %(#{name}="#{format_score(score)}") if score
    end
    %(<stage_scores #{attrs.join(' ')}/>)
  end

  def prompt_version_element(run)
    versions = run['prompt_versions'] || {}
    attrs = versions.map { |stage, version| %(#{stage}="#{CommentBuilder.xml_escape(version)}") }
    %(<prompt_version #{attrs.join(' ')}>#{CommentBuilder.xml_escape(run['prompt_version'])}</prompt_version>)
  end

  def research_response(run)
    response(:open_router, run['research'])
  end

  def response(provider, entry)
    entry && Response.new(provider, json: entry.to_json)
  end

  def format_score(score)
    score ? score.round.to_s : 'N/A'
  end

  def truncate(text, limit)
    text = text.to_s.strip
    text.length > limit ? "#{text[0, limit]}\n…(truncated, #{text.length - limit} more characters)" : text
  end
end
