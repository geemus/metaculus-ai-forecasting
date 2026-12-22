# Run store

Every submitted forecast writes one immutable JSON record (`lib/run_record.rb`)
for later analysis and a future front end. A nightly job adds each resolved
question's outcome and score (`lib/resolution_record.rb`). CI uploads both to
S3.

## Layout

```
runs/{post_id}/{YYYYMMDDTHHMMSSZ}-{github_run_id}-{attempt}.json
resolutions/{post_id}.json
```

- `runs/` is append-only: a key is written once and never rewritten, so
  parallel jobs never conflict and the layout copies unchanged to another
  backend (`aws s3 sync`, a git branch, a local directory).
- `resolutions/` holds one record per post at a known key, overwritten when
  the post is refetched (see [Resolution records](#resolution-records)).
  Resolutions arrive weeks after the forecast and can change, so they are kept
  apart from run records rather than edited into them.
- Readers branch on `schema_version`; old run records are never rewritten.

## Record contents (schema_version 3)

| Field | Contents |
|---|---|
| `status` | `submitted` (this table) or `failed` (see below) |
| `post_id`, `question_id`, `title`, `type`, `test_question` | Identity |
| `recorded_at`, `run` | When, and which CI run and commit |
| `prompt_versions`, `prompt_version` | The version each stage (research, forecast, revision, consensus) actually ran under, and the one they share or `mixed`. Stages are cached per post and reused, so they can predate the commit in `run`. |
| `question` | Full Metaculus post at forecast time, including the community aggregate |
| `news` | `summary` (news_summary.md) and `items` (news.json): the `latest` and `archive` articles, and `search`, the `query` and `categories` searched, the `model` asked for them, and `fallback`, true when its answer was unusable and the question title was searched instead (`search` is absent from older records) |
| `research` | Raw research response |
| `stages.forecast`, `stages.revision` | Raw response per forecaster, plus parsed `value` and `repairs` |
| `stages.pool` | The mechanical pool of the revisions (`lib/pooled_forecast.rb`): `value`, the `providers` pooled, and any `excluded` as unparseable, with why (new in v3; `null` when there was no pool) |
| `stages.consensus` | Raw LLM consensus response, plus parsed `value` and `repairs`. From v3 it is recorded whether or not it was submitted, and is `null` if it failed while the pool was submitted. |
| `submitted_from` | Which stage `submission` came from: `pool`, or `consensus` when there was no pool (new in v3; before it the consensus was always submitted) |
| `system_prompts` | `{sha => text}`: every system prompt a recorded response names by `system_prompt_sha` (new in v2) |
| `mechanical_baseline` | Pooled baseline text shown to the revision and consensus prompts: the same pool as `stages.pool` from v3 |
| `submission` | Payload posted to Metaculus and the comment text |

Raw responses keep `model`, the serving host (`provider`), `usage` (tokens and
cost) and `prompt_version`. `value` is a probability (binary), percentile →
value map with string keys (numeric/discrete), or option → probability map
(multiple choice); `null` if it couldn't be parsed.

### The request behind each response (v2)

Each stage stamps the request it sent onto its response when it generates, so
the request is cached with the output and reused with it: a stage reused from
an earlier run carries the prompt that actually produced it, never a
re-rendering under newer code. Every raw response (research, forecasts,
revisions, consensus) then has:

| Field | Contents |
|---|---|
| `system_prompt_sha` | SHA-256 (hex) of the system prompt, or of the Agent API `instructions` for research. The text is in the record's `system_prompts` under this key. |
| `messages` | The non-system messages exactly as sent. Forecasts and consensus: one user message. Revisions: the forecast prompt, the forecaster's own first answer (assistant), then the Delphi prompt. Research: the Agent API `input` items. |
| `request` | Request parameters: `model` as requested (it may be a `~*-latest` alias; the response's `model` is what served it), `fallback_models` (tried in order if `model` can't be served, when set), `temperature`, `reasoning`, `routing` (OpenRouter provider routing, when set); for research `api: "perplexity_agent"`, `max_steps`, `max_output_tokens`, `tools` and the like. |

The cached response also holds the system prompt text itself; `RunRecord`
moves it into `system_prompts` after checking it hashes to
`system_prompt_sha`, so each text appears once per record. Responses cached
before this change have none of these fields: treat that as "not recorded".

### Parser repairs (v2)

`repairs` lists what the parser had to fix to get `value` out of the raw
content, as `[{"kind": ..., "detail": ...}]`; `[]` when the output parsed
cleanly. It is computed from the raw content when the record is built, so it
is filled in for reused stages too.

| `kind` | When | `detail` |
|---|---|---|
| `probability_clamped` | Binary probability outside [0.001, 0.999] | `{from, to}` |
| `percent_inferred` | A bare number above 1 read as a percentage | `{text}`, plus `option` for multiple choice |
| `missing_percentiles` | Expected percentiles absent | the missing percentiles |
| `monotonic_enforced` | Percentile values decreased; each was raised to at least the previous | the values as written |
| `prefix_stripped` | A percentile value had a prefix such as a currency sign (`$136`) | `{percentile, text}` |
| `unparsed_value` | A percentile line held no number; the percentile counts as missing | `{percentile, text}` |
| `probabilities_sum` | Multiple-choice values sum outside 99–101% (recorded only; pooling renormalizes) | `{sum}` |

A `value` of `null` means parsing failed outright; `repairs` then holds
whatever was recorded before the failure.

Readers handle both versions: v1 records lack `system_prompts`,
`system_prompt_sha`, `messages`, `request` and `repairs`.

A run that ends without a submission writes a failure record instead:
`schema_version`, `status: "failed"`, `post_id`, `test_question`,
`recorded_at`, `run`, `failed_stages` (workflow job names, or `consensus`
when every consensus attempt failed), `error` (when known), and
`question_id`/`title`/`type` if the question could be loaded. consensus.rb
writes it when its retries run out, then exits 1; otherwise the
`record_failure` job in `forecast.yml` writes it when any earlier job fails.
A consensus job that fails before `consensus.rb` can record anything
(checkout, setup) leaves no record. Runs skipped as already
forecast write nothing.

Locally, records land in `tmp/run_store/` (override with `RUN_STORE_DIR`).

## Resolution records

`backfill_resolutions.rb`, run nightly by `.github/workflows/resolutions.yml`,
lists the resolved posts the bot forecast in each tournament in
`tournaments.json` (the same list `tournament.yml` queries), using the
paginated `Metaculus#list_closed_tournament_posts`. It writes
`resolutions/{post_id}.json` for each post resolved in the last 3 days
(`ResolutionRecord::WINDOW_DAYS`).

- **Why one overwritten key:** readers always find the latest outcome at a
  known path. The writer role can't read the bucket, so it can't skip
  unchanged posts. Instead the window keeps nightly uploads to the few posts
  that just resolved, each rewritten on about three nights and then left
  alone.
- **History** is in S3 bucket versioning. Re-resolutions are rare, so
  versions are few. A synced or copied store holds only the latest record.
  Reading earlier versions needs `s3:ListBucketVersions` and
  `s3:GetObjectVersion`.
- **Late changes** (a re-resolution or annulment after the window) are not
  picked up automatically. Run the workflow by hand with **all** checked
  (`--all`) to rewrite every resolved post. Do the same for the first
  backfill.
- **Annulled and ambiguous** questions get records with that `status`, so
  coverage and scoring can exclude them explicitly.

| Field (schema_version 1) | Contents |
|---|---|
| `fetched_at`, `run` | When this copy was fetched, and which CI run and commit |
| `post_id`, `question_id`, `title`, `type` | Identity |
| `tournaments` | Slugs from `tournaments.json` the post was listed under |
| `status` | `resolved`, `annulled` or `ambiguous` (`-1` on older binary questions counts as ambiguous) |
| `resolution`, `resolution_label` | Raw resolution as Metaculus returns it (`yes`/`no`, a number as a string, `below_lower_bound`/`above_upper_bound`, an option label) and `Question#resolution`'s label |
| `actual_resolve_time`, `actual_close_time`, `scheduled_close_time` | Timing |
| `options`, `scaling` | What's needed to read forecast values (multiple-choice labels, the CDF's range and bounds) |
| `score_data` | Our `my_forecasts.score_data` as returned (spot peer score, baseline score, …); `null` or `{}` when unscored |
| `my_forecast` | Our latest forecast as Metaculus has it (`my_forecasts.latest`) |
| `community_aggregate_method`, `community_aggregate` | `latest` from the question's `default_aggregation_method`, else whichever of `recency_weighted` or `unweighted` is present ; after close it is the aggregate at close. **In practice `null`:** Metaculus hides the community prediction from the bot's token on these tournaments (every resolved post in minibench, summer- and fall-futureeval-2026 returned `latest: null`, even after the tournament ended). Kept so the record fills in if that changes. |

## AWS setup

CI authenticates with GitHub OIDC, so there are no stored AWS keys. Until the
repository variables below are set, the upload is skipped and records are
kept only as short-lived Actions artifacts (`{post_id}.run_record`).

The record and upload steps can't fail a run, so problems show up instead as a
**Run store** warning on the workflow run's summary page
(`.github/scripts/check_run_store_upload.sh`). It fires when a submitted or
failed run wrote no record, when the variables aren't set, or when the AWS
login or the upload fails. Runs skipped as already forecast stay silent, and
so do resolution runs with nothing newly resolved.

1. **Bucket**: create a private bucket (block all public access) and turn on
   versioning.
2. **OIDC provider**: in IAM, add an identity provider of type OpenID Connect
   with URL `https://token.actions.githubusercontent.com` and audience
   `sts.amazonaws.com` (skip if the account already has it).
3. **Role** with this trust policy (it only trusts this repository's `main` branch):

   ```json
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Effect": "Allow",
       "Principal": { "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com" },
       "Action": "sts:AssumeRoleWithWebIdentity",
       "Condition": {
         "StringEquals": {
           "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
           "token.actions.githubusercontent.com:sub": "repo:geemus/metaculus-ai-forecasting:ref:refs/heads/main"
         }
       }
     }]
   }
   ```

   and this permissions policy (write-only to the record prefixes, no delete):

   ```json
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Effect": "Allow",
       "Action": "s3:PutObject",
       "Resource": ["arn:aws:s3:::<BUCKET>/runs/*", "arn:aws:s3:::<BUCKET>/resolutions/*"]
     }]
   }
   ```

   The resolution backfill needs nothing more: it only writes. Reading jobs
   added later (a front-end build, scoring from the store) need
   `s3:GetObject` and `s3:ListBucket` on the bucket, plus
   `s3:ListBucketVersions` and `s3:GetObjectVersion` to read earlier copies of
   a resolution. Give them a separate role or extend this one.
4. **Repository variables** (Settings → Secrets and variables → Actions →
   Variables): `RUN_STORE_BUCKET`, `RUN_STORE_ROLE_ARN`, and optionally
   `RUN_STORE_REGION` (default `us-east-1`).

## Reading records

```bash
aws s3 sync s3://<BUCKET>/runs ./store/runs
aws s3 sync s3://<BUCKET>/resolutions ./store/resolutions
duckdb -c "select post_id, type, prompt_version, stages.consensus.value
           from read_json_auto('store/runs/**/*.json')"
duckdb -c "select post_id, status, resolution, score_data.spot_peer_score
           from read_json_auto('store/resolutions/*.json')"
# earlier copies of one resolution
aws s3api list-object-versions --bucket <BUCKET> --prefix resolutions/1234.json
```

or in Ruby: `RunStoreReader.new(store: RunStore.new(root: './store'))`, which
gives the latest submitted run per post (test questions left out) joined to
its resolution. To browse them, build the local analysis site:
`ruby site.rb --sync` (see [site.md](site.md)).

## Scores

`lib/scoring.rb` scores every pipeline stage of a resolved question as if it
had been submitted: each forecaster's first forecast and revision, the
mechanical pool of each, the LLM consensus, what was `submitted` (the pool
from v3, the consensus before), and the community aggregate when the
snapshot has it (it usually doesn't: Metaculus hides it from the bot). Scores
are Metaculus spot baseline scores, so they share units with
`score_data.spot_baseline_score`; binary and multiple choice also get a Brier
score. On top of those it reports paired comparisons (revision vs first
forecast, consensus vs pool: whether the consensus's edits to the pool gain
score), calibration of the submitted forecast, where numeric outcomes fell in
its CDF, and whether forecaster disagreement predicts a low score.
`scores.rb` also reports the parser repair rate per stage and forecaster over
every submitted run that recorded `repairs` (resolved or not), and the mean
score of repaired vs clean stage outputs on resolved questions.

```bash
ruby scores.rb                        # report over every joined run + resolution
ruby scores.rb --tournament minibench
ruby scores.rb --json                 # per-question scores and summary
ruby scores.rb --check-metaculus      # score the forecast Metaculus holds and
                                      # compare with its spot_baseline_score
```

`scores.rb`, `tournament_retro.rb` and `site.rb` sync `runs/` and
`resolutions/` into `RUN_STORE_DIR` (default `tmp/run_store`) before reading,
when a bucket is known (`--bucket`, `RUN_STORE_BUCKET`, or the repository
variable via `gh`; `lib/run_store_sync.rb`). `--no-sync` reads what's already
there.

`tournament_retro.rb` uses the same scores. Questions with a
run record get the record's full data plus their scores, and the questions
`Scoring.select_for_excerpts` picks (the lowest submitted scores, a forecaster
beating the submitted forecast by 25+ points, revisions that moved 0.15+) also get the
full research brief and every stage's response. Questions without a record
fall back to the Metaculus pipeline comment.
