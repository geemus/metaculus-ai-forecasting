#!/usr/bin/env ruby
# frozen_string_literal: true

# Builds the static analysis site (lib/site_builder.rb) from the run store
# into tmp/site/, and optionally serves it. See docs/site.md.
#
#   rake site                     # sync, build and serve on http://localhost:8080
#   rake site:tests               # the same, keeping test questions
#
#   ruby site.rb [options]        # build only; see --help
#
# The bucket comes from --bucket, else RUN_STORE_BUCKET, else the repository's
# RUN_STORE_BUCKET Actions variable (read with `gh`). With a bucket, the store
# is synced first with `aws s3 sync` and your own AWS credentials; --no-sync
# skips that.

require 'optparse'

require_relative 'lib/utility'
require_relative 'lib/run_store_sync'
require_relative 'lib/site_builder'
require_relative 'lib/site_server'

options = { sync: nil, include_tests: false, out: SiteBuilder::DEFAULT_OUT, bucket: nil, serve: nil }
OptionParser.new do |opts|
  opts.banner = 'Usage: ruby site.rb [options]'
  opts.on('--[no-]sync', 'aws s3 sync the store first (default: when a bucket is known)') { |v| options[:sync] = v }
  opts.on('--bucket NAME', 'Bucket to sync from (default: RUN_STORE_BUCKET, then the repo variable via gh)') { |b| options[:bucket] = b }
  opts.on('-t', '--include-tests', 'Keep test questions') { options[:include_tests] = true }
  opts.on('-s', '--serve [PORT]', Integer, 'Serve the site after building (default port 8080)') { |p| options[:serve] = p || 8080 }
  opts.on('--out DIR', "Output directory (default: #{SiteBuilder::DEFAULT_OUT})") { |d| options[:out] = d }
end.parse!

store = RunStore.new
RunStoreSync.run(store: store, sync: options[:sync], bucket: options[:bucket])

index = SiteBuilder.build(store: store, out: options[:out], include_tests: options[:include_tests])
counts = index['counts']
Formatador.display_line("[green]# Site: #{index['posts'].length} posts from #{index['store']} → #{options[:out]}[/]")
Formatador.display_line("Read #{counts['run_records']} run records and #{counts['resolution_records']} resolution records.")
Formatador.display_line("[yellow]Excluded #{counts['test_posts_excluded']} test-question posts; pass --include-tests to keep them.[/]") if counts['test_posts_excluded'].positive?
if counts['run_records'].zero?
  Formatador.display_line("[yellow]No run records under #{File.join(index['store'], 'runs')}. " \
                          'Sync with --sync, or set RUN_STORE_DIR to where they are.[/]')
end

if options[:serve]
  Formatador.display_line("[green]# Serving on http://localhost:#{options[:serve]}  (Ctrl-C to stop)[/]")
  SiteServer.new(options[:out], port: options[:serve]).start
else
  Formatador.display_line('View: ruby site.rb --no-sync --serve   (or rake site)')
end
