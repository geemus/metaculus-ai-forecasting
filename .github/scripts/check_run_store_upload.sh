#!/usr/bin/env bash
# Surface run-record problems as a warning on the workflow run's summary page.
# The record and upload steps use continue-on-error so they can never fail a
# forecast, which also means a broken upload otherwise shows as a green step.
#
# Inputs (environment):
#   RUN_STORE_BUCKET, RUN_STORE_ROLE_ARN  repository variables (empty if unset)
#   AWS_OUTCOME, UPLOAD_OUTCOME           outcomes of the credentials and copy steps
#   SUBMITTED_MARKER                      optional: a file that exists only if this
#                                         run submitted. When set and absent, a
#                                         missing record is expected (the run was
#                                         skipped as already forecast).
set -euo pipefail

warn() {
  echo "::warning title=Run store::$1"
  {
    echo '> [!WARNING]'
    echo "> **Run store:** $1"
    echo
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}

if ! compgen -G 'tmp/run_store/runs/*/*.json' > /dev/null; then
  if [ -n "${SUBMITTED_MARKER:-}" ] && [ ! -e "$SUBMITTED_MARKER" ]; then
    exit 0
  fi
  warn 'No run record was written for this run (see the record step log for a WARNING).'
  exit 0
fi

if [ -z "${RUN_STORE_BUCKET:-}" ] || [ -z "${RUN_STORE_ROLE_ARN:-}" ]; then
  warn 'Run record kept only as an Actions artifact: the RUN_STORE_BUCKET and RUN_STORE_ROLE_ARN repository variables are not both set.'
elif [ "${AWS_OUTCOME:-}" != 'success' ]; then
  warn "Run record not uploaded to S3: the AWS credentials step ended '${AWS_OUTCOME:-not run}' (check the role's trust policy)."
elif [ "${UPLOAD_OUTCOME:-}" != 'success' ]; then
  warn "Run record not uploaded to S3: the upload step ended '${UPLOAD_OUTCOME:-not run}' (check the role's s3:PutObject permission)."
fi
