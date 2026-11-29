#!/usr/bin/env ruby
# frozen_string_literal: true

# Builds the static analysis site (lib/site_builder.rb) from the run store
# into tmp/site/. See docs/site.md.
#
#   ruby site.rb                  # build from RUN_STORE_DIR (default tmp/run_store/)
#   ruby site.rb --sync           # first `aws s3 sync` runs/ and resolutions/ from
#                                 # RUN_STORE_BUCKET, with your own AWS credentials
#   ruby site.rb --include-tests  # keep test questions (578, 14333, 22427, 38880)
#   python3 -m http.server 8080 -d tmp/site   # then open http://localhost:8080

require 'optparse'

require_relative 'lib/utility'
require_relative 'lib/site_builder'

options = { sync: false, include_tests: false, out: SiteBuilder::DEFAULT_OUT, bucket: ENV.fetch('RUN_STORE_BUCKET', nil) }
OptionParser.new do |opts|
  opts.banner = 'Usage: ruby site.rb [--sync] [--bucket NAME] [--include-tests] [--out DIR]'
  opts.on('--sync', 'aws s3 sync the store from the bucket first') { options[:sync] = true }
  opts.on('--bucket NAME', 'Bucket to sync from (default: RUN_STORE_BUCKET)') { |b| options[:bucket] = b }
  opts.on('--include-tests', 'Keep test questions') { options[:include_tests] = true }
  opts.on('--out DIR', "Output directory (default: #{SiteBuilder::DEFAULT_OUT})") { |d| options[:out] = d }
end.parse!

store = RunStore.new

if options[:sync]
  abort 'ERROR: --sync needs a bucket (--bucket or RUN_STORE_BUCKET)' if options[:bucket].to_s.empty?
  %w[runs resolutions].each do |prefix|
    Formatador.display_line("[green]# Syncing s3://#{options[:bucket]}/#{prefix} → #{store.root}/#{prefix}[/]")
    system('aws', 's3', 'sync', "s3://#{options[:bucket]}/#{prefix}", File.join(store.root, prefix), '--only-show-errors') ||
      abort("ERROR: aws s3 sync failed for #{prefix}/")
  end
end

index = SiteBuilder.build(store: store, out: options[:out], include_tests: options[:include_tests])
counts = index['counts']
Formatador.display_line("[green]# Site: #{index['posts'].length} posts from #{index['store']} → #{options[:out]}[/]")
Formatador.display_line("Read #{counts['run_records']} run records and #{counts['resolution_records']} resolution records.")
Formatador.display_line("[yellow]Excluded #{counts['test_posts_excluded']} test-question posts; pass --include-tests to keep them.[/]") if counts['test_posts_excluded'].positive?
if counts['run_records'].zero?
  Formatador.display_line("[yellow]No run records under #{File.join(index['store'], 'runs')}. " \
                          'Sync with --sync, or set RUN_STORE_DIR to where they are.[/]')
end
Formatador.display_line("View: python3 -m http.server 8080 -d #{options[:out]}   (then open http://localhost:8080)")
