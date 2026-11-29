# frozen_string_literal: true

require 'time'

require_relative 'run_store'

# Read side of the run store, shared by the retro, scores.rb and the front end:
# the latest submitted run per post (test questions and failed runs left out)
# joined to its resolution record.
#
# Point it at a local copy of the bucket:
#
#   aws s3 sync s3://<BUCKET>/runs tmp/run_store/runs
#   aws s3 sync s3://<BUCKET>/resolutions tmp/run_store/resolutions
class RunStoreReader
  attr_reader :store, :include_tests

  # include_tests: keep posts that are test questions (TestQuestions).
  def initialize(store: RunStore.new, include_tests: false)
    @store = store
    @include_tests = include_tests
  end

  # { post_id => [records, oldest first] }: every run of each post, failures
  # included (the site's run history). Each record carries its store `key`.
  def runs_by_post
    @runs_by_post ||= begin
      by_post = store.list('runs').each_with_object({}) do |key, posts|
        record = read(key)
        (posts[record['post_id']] ||= []) << record.merge('key' => key) if record
      end
      by_post.reject! { |_, records| records.any? { |r| r['test_question'] } } unless include_tests
      by_post.transform_values { |records| records.sort_by { |r| r['recorded_at'].to_s } }
    end
  end

  # { post_id => record } for the newest submitted run of each post.
  # A post can have several records (workflow re-runs, re-forecasts); the
  # latest is what Metaculus scored.
  def latest_runs
    @latest_runs ||= runs_by_post.filter_map do |post_id, records|
      latest = records.select { |r| r['status'] == 'submitted' }.last
      [post_id, latest] if latest
    end.to_h
  end

  def latest_run(post_id)
    latest_runs[post_id.to_i]
  end

  # { post_id => resolution record }
  def resolutions
    @resolutions ||= store.list('resolutions').each_with_object({}) do |key, by_post|
      record = read(key)
      by_post[record['post_id']] = record if record
    end
  end

  def resolution(post_id)
    resolutions[post_id.to_i]
  end

  # [[run, resolution], ...] for posts with both, optionally only those
  # resolved under tournament (a slug from tournaments.json).
  def joined(tournament: nil)
    latest_runs.filter_map do |post_id, run|
      resolution = resolutions[post_id]
      next unless resolution
      next if tournament && !Array(resolution['tournaments']).include?(tournament)

      [run, resolution]
    end
  end

  private

  # A record that won't parse is skipped with a warning rather than stopping
  # every reader.
  def read(key)
    store.get(key)
  rescue StandardError => e
    warn "WARNING: skipping #{key}: #{e.class}: #{e.message}"
    nil
  end
end
