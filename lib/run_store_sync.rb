# frozen_string_literal: true

require 'English'
require 'formatador'

require_relative 'run_store'

# Pulls a local copy of the run store from S3 before reading it, shared by
# site.rb, tournament_retro.rb and scores.rb. Uses `aws s3 sync` with your own
# AWS credentials (s3:GetObject, s3:ListBucket), so it only fetches new files.
#
# The bucket comes from an explicit value (--bucket), else RUN_STORE_BUCKET,
# else the repository's RUN_STORE_BUCKET Actions variable (read with `gh`).
module RunStoreSync
  PREFIXES = %w[runs resolutions].freeze

  module_function

  # The bucket to sync from, or nil when none is known.
  def bucket(explicit = nil)
    [explicit, ENV.fetch('RUN_STORE_BUCKET', nil)].find { |b| !b.to_s.empty? } || repo_bucket
  end

  # The repository's Actions variable, so nothing needs configuring locally.
  # Nil if gh is missing, not logged in, or the variable isn't set.
  def repo_bucket
    out = IO.popen(%w[gh variable get RUN_STORE_BUCKET], err: File::NULL, &:read)
    $CHILD_STATUS&.success? && !out.strip.empty? ? out.strip : nil
  rescue SystemCallError
    nil
  end

  # Syncs runs/ and resolutions/ into the store unless sync is false.
  # sync: true requires a bucket; nil syncs when one is known.
  def run(store: RunStore.new, sync: nil, bucket: nil)
    name = bucket(bucket) unless sync == false
    if sync.nil? ? name.nil? : !sync
      Formatador.display_line("[yellow]# Not syncing: reading what's already in #{store.root}[/]")
      return
    end
    abort 'ERROR: --sync needs a bucket (--bucket, RUN_STORE_BUCKET, or the repo variable via gh)' unless name

    PREFIXES.each do |prefix|
      Formatador.display_line("[green]# Syncing s3://#{name}/#{prefix} → #{store.root}/#{prefix}[/]")
      system('aws', 's3', 'sync', "s3://#{name}/#{prefix}", File.join(store.root, prefix), '--only-show-errors') ||
        abort("ERROR: aws s3 sync failed for #{prefix}/")
    end
  end
end
