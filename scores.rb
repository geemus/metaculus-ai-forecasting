#!/usr/bin/env ruby
# frozen_string_literal: true

# Stage scores from a local copy of the run store (lib/scoring.rb), with no
# Metaculus or LLM calls. The store is synced from S3 first when a bucket is
# known (lib/run_store_sync.rb); --no-sync skips that, --bucket NAME picks one.
#
#   ruby scores.rb                        # every scored question
#   ruby scores.rb --tournament minibench # one tournament
#   ruby scores.rb --json                 # per-question scores and summary as JSON
#   ruby scores.rb --check-metaculus      # our scoring of the submitted forecast vs
#                                         # Metaculus's spot_baseline_score

require 'json'
require_relative 'lib/run_store_reader'
require_relative 'lib/run_store_sync'
require_relative 'lib/scoring'

args = ARGV.dup
tournament = (i = args.index('--tournament')) && args[i + 1]
reader = RunStoreReader.new
sync = if args.include?('--no-sync')
         false
       elsif args.include?('--sync')
         true
       end
bucket = (i = args.index('--bucket')) && args[i + 1]
# With --json, sync output goes to stderr so stdout stays valid JSON.
if args.include?('--json')
  real_stdout = $stdout
  $stdout = $stderr
end
RunStoreSync.run(store: reader.store, sync: sync, bucket: bucket)
$stdout = real_stdout if real_stdout

if args.include?('--check-metaculus')
  # Needs only resolution records: each holds the forecast Metaculus scored
  # (my_forecast) and the score it gave (score_data.spot_baseline_score).
  rows = reader.resolutions.values.filter_map do |res|
    next unless res['status'] == 'resolved' && (theirs = res.dig('score_data', 'spot_baseline_score'))
    next if tournament && !Array(res['tournaments']).include?(tournament)

    question = Metaculus::Question.new(data: { 'question' => res.slice('type', 'scaling', 'options') })
    value = Scoring.normalize(question, res.dig('my_forecast', 'forecast_values'))
    ours = Scoring.spot_score(question, value, res['resolution'])
    [res['post_id'], res['type'], ours, theirs] if ours
  end
  puts "Compared #{rows.length} resolved questions with a Metaculus spot_baseline_score."
  rows.group_by { |r| r[1] }.sort.each do |type, group|
    diffs = group.map { |_, _, ours, theirs| (ours - theirs).abs }
    puts format('%<t>-16s n=%<n>3d  mean |diff| %<m>7.3f  max %<x>7.3f', t: type, n: group.length, m: diffs.sum / diffs.length, x: diffs.max)
  end
  puts "\nLargest differences (post_id, type, ours, Metaculus):"
  rows.max_by(5) { |_, _, ours, theirs| (ours - theirs).abs }.each do |post_id, type, ours, theirs|
    puts format('  %<p>d %<t>s %<o>.2f %<m>.2f', p: post_id, t: type, o: ours, m: theirs)
  end
  exit
end

scores = reader.joined(tournament: tournament).filter_map { |run, res| Scoring.question_scores(run, res) }
summary = Scoring.summary(scores)

# Repair rates count every submitted run, resolved or not; with --tournament,
# runs whose question snapshot lists that tournament.
runs = reader.latest_runs.values.select do |run|
  tournament.nil? || Array(run.dig('question', 'projects', 'tournament')).any? { |t| t['slug'] == tournament }
end
repairs = Scoring.repair_summary(runs, scores)

if args.include?('--json')
  puts JSON.pretty_generate('summary' => summary, 'repairs' => repairs, 'questions' => scores)
else
  puts "Run records: #{reader.latest_runs.length} posts; resolution records: #{reader.resolutions.length}."
  puts Scoring.report(summary)
  puts '', Scoring.repair_report(repairs)
end
