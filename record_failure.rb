#!/usr/bin/env ruby
# frozen_string_literal: true

# Writes a failure run record (lib/run_record.rb) for a pipeline run that
# ended before submitting, so coverage can tell "ran and failed" from "never
# ran". CI calls it from the record_failure job with the workflow's `needs`
# context as JSON; the jobs whose result is "failure" are the failed stages.
#
#   NEEDS_JSON='{"research":{"result":"failure"}}' ruby record_failure.rb <post_id>

require_relative 'lib/script_helpers'

post_id = ARGV[0] || raise('post id argument is required')

needs = JSON.parse(ENV.fetch('NEEDS_JSON', '{}'))
failed_stages = needs.select { |_job, info| info['result'] == 'failure' }.keys

question = begin
  fetch_question(post_id)
rescue StandardError, SystemExit => e
  warn "WARNING: question unavailable for failure record: #{e.message}"
  nil
end

key = RunRecord.save_failure(post_id: post_id, failed_stages: failed_stages, question: question)
Formatador.display_line("[red]# Run record (failed): #{key}[/]") if key
