#!/usr/bin/env ruby
# frozen_string_literal: true

# Writes a resolution record (lib/resolution_record.rb) for each resolved post
# the bot forecast in the active tournaments (tournaments.json), to
# tmp/run_store/resolutions/{post_id}.json. CI then copies them to S3.
#
#   ruby backfill_resolutions.rb          # posts resolved in the last 3 days
#   ruby backfill_resolutions.rb --all    # every resolved post (backfill / repair)

require_relative 'lib/script_helpers'
require_relative 'lib/tournaments'
require_relative 'lib/resolution_record'

all = ARGV.include?('--all')
forecaster_id = ENV.fetch('METACULUS_BOT_ID') { raise 'METACULUS_BOT_ID is required' }

posts_by_tournament = Tournaments::ACTIVE.to_h do |slug|
  posts = Metaculus.list_closed_tournament_posts(slug, forecaster_id: forecaster_id, statuses: %w[resolved], with_cp: true)
  Formatador.display_line("# #{slug}: #{posts.length} resolved posts forecast")
  [slug, posts]
end

merged = ResolutionRecord.merge_by_post(posts_by_tournament)
selected = ResolutionRecord.select(merged.values.map(&:first), all: all).to_set { |post| post['id'] }

fetched_at = Time.now
keys = merged.filter_map do |post_id, (post, slugs)|
  next unless selected.include?(post_id)

  ResolutionRecord.save(post, tournaments: slugs, fetched_at: fetched_at)
end

scope = all ? 'all resolved posts' : "resolved in the last #{ResolutionRecord::WINDOW_DAYS} days"
summary = "Resolution records: wrote #{keys.length} of #{selected.size} selected (#{scope}); " \
          "#{merged.size} resolved posts forecast across #{Tournaments::ACTIVE.length} tournaments."
Formatador.display_line("[green]# #{summary}[/]")
keys.each { |key| puts key }
File.write(ENV['GITHUB_STEP_SUMMARY'], "#{summary}\n", mode: 'a') if ENV['GITHUB_STEP_SUMMARY']

# A record that failed to save was warned about above; fail the job so it's seen.
exit(1) if keys.length < selected.size
