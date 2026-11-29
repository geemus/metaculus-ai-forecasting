# frozen_string_literal: true

require 'time'

require_relative 'metaculus'
require_relative 'run_record'
require_relative 'run_store'

# One JSON record per resolved post we forecast: the outcome, our score, our
# final forecast and the community aggregate, as Metaculus reports them. A
# nightly job (backfill_resolutions.rb) writes them to
# resolutions/{post_id}.json, separate from the immutable run records.
#
# Unlike run records, a resolution record is overwritten in place when the
# post is refetched, so readers always find the latest at one known key; in
# S3, bucket versioning keeps the earlier copies. Nightly runs only refetch
# posts resolved within WINDOW_DAYS, so a post is rewritten a few times around
# its resolution and then left alone. A later change (re-resolution,
# annulment) is picked up by a run with `--all`.
#
# Annulled and ambiguous questions get records too, with that `status`, so
# coverage and scoring can exclude them explicitly.
#
# Bump SCHEMA_VERSION on any change a reader would need to handle.
module ResolutionRecord
  SCHEMA_VERSION = 1
  WINDOW_DAYS = 3
  STATUSES = %w[resolved annulled ambiguous].freeze

  module_function

  # post: raw post hash from the Metaculus posts API (with my_forecasts and,
  # if listed with_cp, aggregations). tournaments: slugs it was listed under.
  def build(post, tournaments: [], fetched_at: Time.now)
    question = Metaculus::Question.new(data: post)
    q = post['question']
    method, aggregate = community_aggregate(q)
    {
      'schema_version' => SCHEMA_VERSION,
      'fetched_at' => fetched_at.utc.iso8601,
      'run' => RunRecord.run_metadata,
      'post_id' => post['id'],
      'question_id' => q['id'],
      'title' => post['title'] || q['title'],
      'type' => q['type'],
      'tournaments' => tournaments,
      'status' => status(q['resolution']),
      'resolution' => q['resolution'],
      'resolution_label' => question.resolution,
      'actual_resolve_time' => q['actual_resolve_time'],
      'actual_close_time' => q['actual_close_time'],
      'scheduled_close_time' => q['scheduled_close_time'],
      'options' => q['options'],
      'scaling' => q['scaling'],
      'score_data' => q.dig('my_forecasts', 'score_data'),
      'my_forecast' => q.dig('my_forecasts', 'latest'),
      # After close, "latest" is the aggregate as it stood at close.
      'community_aggregate_method' => method,
      'community_aggregate' => aggregate
    }
  end

  AGGREGATION_METHODS = %w[recency_weighted unweighted].freeze

  # [method, latest] for the question's own aggregation method, else the first
  # known method present. Metaculus hides the aggregate from the bot on our
  # tournaments, so latest is nil in practice (see docs/run_store.md).
  def community_aggregate(question)
    aggregations = question['aggregations'] || {}
    method = [question['default_aggregation_method'], *AGGREGATION_METHODS].compact.find { |m| aggregations[m] }
    [method, method && aggregations.dig(method, 'latest')]
  end

  # resolved / annulled / ambiguous from the raw resolution. Older binary
  # questions encode ambiguous as -1. Nil if the question isn't resolved.
  def status(raw)
    return nil if raw.nil?

    case raw.to_s.downcase
    when 'annulled' then 'annulled'
    when 'ambiguous', '-1' then 'ambiguous'
    else 'resolved'
    end
  end

  # Posts worth a record: single-question posts with a resolution, and (unless
  # all) resolved within window_days of now. A post without
  # actual_resolve_time is kept, since its age can't be told.
  def select(posts, now: Time.now, window_days: WINDOW_DAYS, all: false)
    cutoff = now - (window_days * 86_400)
    posts.select do |post|
      q = post['question']
      next false unless q && !q['resolution'].nil?
      next true if all

      resolved_at = q['actual_resolve_time']
      resolved_at.nil? || Time.parse(resolved_at) >= cutoff
    end
  end

  # { post_id => [post, [tournament slugs]] } from { slug => posts }, so a post
  # listed in two tournaments is recorded once.
  def merge_by_post(posts_by_tournament)
    posts_by_tournament.each_with_object({}) do |(slug, posts), merged|
      posts.each do |post|
        entry = merged[post['id']] ||= [post, []]
        entry[1] << slug
      end
    end
  end

  # Build and store a record, returning its key. Never raises, so one bad
  # post doesn't stop the rest of the backfill.
  def save(post, store: RunStore.new, **)
    store.put(RunStore.resolution_key(post['id']), build(post, **), overwrite: true)
  rescue StandardError => e
    warn "WARNING: failed to save resolution record for #{post['id']}: #{e.class}: #{e.message}"
    nil
  end
end
