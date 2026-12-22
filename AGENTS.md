# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

This is a GitHub project hosted at https://github.com/geemus/metaculus-ai-forecasting.
The `gh` CLI is available and authenticated — use it for issues, PRs, and other GitHub operations.

## Commands

```bash
# Install dependencies
bundle install

# Run tests
bundle exec rake test

# Lint (CI runs this; -a applies safe autocorrections)
bundle exec rubocop -a

# Run a single forecast (post_id, provider name)
ruby forecast.rb <post_id> <provider>

# Run end-to-end pipeline for a question
ruby ete.rb <post_id>

# Run research phase only
ruby tools_research.rb <post_id>

# Run news gathering only
ruby news.rb <post_id>

# Generate consensus from existing forecasts
ruby consensus.rb <post_id>

# Sync the run store from S3, build the analysis site and serve it on http://localhost:8080
rake site          # rake site:tests keeps test questions; rake site:build skips serving

# Use test question IDs (defined in lib/utility.rb) to avoid skip logic
# Binary: 578, Numeric: 14333, Multiple Choice: 22427, Discrete: 38880
ruby forecast.rb 578 openai
```

## Workflow

### Branching and PRs

- Always create a feature branch for new work. Never push directly to `main`.
- Name branches descriptively: `feature/<thing>`, `fix/<thing>`, `refactor/<thing>`.
- Open a PR from the feature branch against `main`. Use `gh pr create`.

### Issue spec sync

- Before writing code, smoke-test any new library API with a quick `ruby -e` one-liner. Specs in issues sometimes assume operators or functions that don't match the library's actual API. Verify first.
- When implementation diverges from the issue spec (different operators, function names, API shape, simplified approach), update the issue body to reflect what was actually built. The spec in the issue should stay accurate for future readers.
- Use `gh issue edit <n> --body-file -` to update the spec in-place.

## Architecture

This is a multi-stage AI forecasting pipeline that submits probability forecasts to [Metaculus](https://metaculus.com) tournaments. It runs on GitHub Actions (triggered by `tournament.yml` every 20 minutes) and uses multiple LLM providers in parallel to generate diverse, calibrated forecasts.

### Pipeline Stages

```
news.rb → tools_research.rb → forecast.rb (×3 forecasters) → revise_forecast.rb (×3) → consensus.rb (submits the pool)
```

1. **News** (`news.rb`) - Fetches and categorizes relevant news via AskNews API
2. **Research** (`tools_research.rb`) - Deep research using Claude Opus with web search tools
3. **Forecast** (`forecast.rb`) - 3 independent forecasters (OpenAI, Gemini, DeepSeek)
4. **Revise** (`revise_forecast.rb`) - Each forecaster sees peers' estimates and revises
5. **Consensus** (`consensus.rb`) - Submits the mechanical pool of the revisions (`lib/pooled_forecast.rb`: log-odds mean, softmax-of-log mean, or quantile average, over forecasts that parsed completely, at least 2). It also runs an LLM consensus on DeepSeek (`~deepseek/deepseek-pro-latest` via OpenRouter, the `:deepseek` provider default) and records and scores it without submitting it, so retros can keep testing `consensus vs pool`. The consensus is submitted only when there is no pool. The switch was made because the consensus's edits to the pool lost score (MiniBench: −0.85 a question, 21 better vs 30 worse).

### Key Files

- **`lib/provider.rb`** - Multi-provider LLM factory. `Provider::FORECASTERS` — the forecaster ensemble (`:openai`, `:gemini`, `:deepseek`) — is loaded from `forecasters.json`, the single source of truth that CI also reads directly. Every provider routes through OpenRouter (`lib/open_router.rb`). `:deepseek` adds `Provider::DEEPSEEK_ROUTING`: DeepInfra is pinned as the primary host, falling back only to hosts that support every request parameter at fp8 or better; the serving host is recorded per forecaster in the pipeline comment (`host=`). It falls back to a pinned release when the latest one has no eligible host, and runs at `high` reasoning effort, where the other providers use the `medium` default. (`:anthropic` is retained as a provider, used by `tournament_retro.rb`, but is in neither the forecaster ensemble nor consensus, which runs on `:deepseek`. Perplexity is still used for web search in the research phase via the Agent API in `tools_research.rb`, but is no longer a forecaster.)
- **`lib/metaculus.rb`** - Metaculus API client. `Question` class wraps question data; handles all 4 question types (binary, numeric, discrete, multiple_choice).
- **`lib/prompts.rb`** - System prompts and ERB templates. `SUPERFORECASTER_SYSTEM_PROMPT` encodes the Bayesian methodology (base rates, explicit adjustments, uncertainty calibration). Each system prompt opens with an `# Objective` block — the stage's terminal goal (expected log score for forecaster and consensus; downstream forecast accuracy for the researcher) plus ranked tie-breakers for conflicting rules. New rules should be justifiable as a means to that objective; rules that correct an observed model bias are labelled as empirical corrections so retros can retest them.
- **`lib/response.rb`** - Parses LLM responses across providers. Extracts XML-tagged forecast values (`<probability>`, `<percentiles>`, `<probabilities>`).
- **`lib/prompt_version.rb`** - Content hash of `lib/prompts.rb` + `lib/prompt_templates/*`. Each stage stamps it into its cached JSON when it generates (cached stages are reused across runs), the pipeline comment records it per stage in `<prompt_version>`, and the retro groups questions by it.
- **`lib/run_record.rb`** / **`lib/run_store.rb`** - After a successful submission, `consensus.rb` writes one immutable JSON record of the whole run (question snapshot, news, research, every stage's raw response plus parsed value, submission) to `tmp/run_store/runs/{post_id}/{timestamp}-{run_id}.json`. Runs that end without a submission write a `status: "failed"` record instead (consensus.rb when its retries run out, otherwise `record_failure.rb` from the `record_failure` CI job). CI uploads it to S3 via OIDC once the `RUN_STORE_*` repo variables are set (see `docs/run_store.md`). Each stage stamps the request it sent (`system_prompt_sha`, `messages`, `request`; `ResponseHelpers#record_request!`) onto its cached response, so reused stages carry their own prompt; the record dedupes system prompt texts into a top-level `system_prompts` map and adds each stage's parser `repairs`. The record's `submitted_from` says whether the pool or the consensus was submitted (`stages.pool` holds the pool). Records are append-only; bump `RunRecord::SCHEMA_VERSION` (now 3) when changing their shape.
- **`lib/resolution_record.rb`** - Nightly resolution backfill (`backfill_resolutions.rb`, `.github/workflows/resolutions.yml`): for each resolved post the bot forecast in the tournaments in `tournaments.json`, writes the outcome, `status` (resolved / annulled / ambiguous), `score_data`, our final forecast and the community aggregate at close to `tmp/run_store/resolutions/{post_id}.json`, then CI uploads it like run records. Unlike run records, the key is overwritten in place (S3 versioning keeps history). Nightly runs only take posts resolved in the last 3 days; run with `--all` (the workflow's **all** input) to backfill or pick up a late re-resolution. Bump `ResolutionRecord::SCHEMA_VERSION` when changing the shape. `tournaments.json` (`lib/tournaments.rb`) is the single list of active tournaments, also read by `tournament.yml`.
- **`lib/site_builder.rb`** / **`site.rb`** / **`site/`** - Local static analysis site over the run store (`docs/site.md`). `rake site` (`site.rb --serve`) `aws s3 sync`s `runs/` and `resolutions/` into `RUN_STORE_DIR` when a bucket is known (`--bucket`, `RUN_STORE_BUCKET`, or the repo variable via `gh`), then writes `tmp/site/`: the single-page app from `site/` (plain JS, hand-drawn SVG, no dependencies) plus `data/index.json` and `data/posts/{post_id}.json` (latest submitted run, run history, resolution). It must be served over HTTP, not opened via `file://`; `--serve` uses the built-in `lib/site_server.rb`. Test questions are excluded unless `--include-tests`.
- **`lib/scoring.rb`** / **`lib/run_store_reader.rb`** / **`scores.rb`** - Deterministic stage scores on resolved questions (`docs/run_store.md#scores`). `RunStoreReader` loads a local copy of the run store: the latest submitted run per post (test questions dropped) joined to its resolution record; the retro, `scores.rb` and `lib/site_builder.rb` all read through it. `Scoring.question_scores(run, resolution)` scores each forecaster's first forecast and revision, the mechanical pool of each (`Scoring.pooled_value`, also the site's baseline), the LLM consensus's own output, what was `submitted` (the payload) and the community when present, as Metaculus spot baseline scores (plus Brier for binary and multiple choice); `Scoring.summary`/`report` add paired comparisons, calibration, PIT deciles and disagreement-vs-score. `ruby scores.rb --check-metaculus` checks the formula against Metaculus's own `spot_baseline_score`.
- **`tournament_retro.rb`** / **`lib/retro_data.rb`** - The LLM retro over a tournament's resolved questions (`ruby tournament_retro.rb <tournament>`, run locally; like `scores.rb` and `site.rb` it first syncs the run store from S3 via `lib/run_store_sync.rb` when a bucket is known, `--no-sync` to skip). Questions with a run record are built from it (`RetroData.record_tags`, same element names as the pipeline comment plus scores) and the computed score report goes into the prompt; questions picked by `Scoring.select_for_excerpts` also get their full research and every stage's response, capped. Questions without a record fall back to the Metaculus pipeline comment.
- **`lib/utility.rb`** - File-based caching in `tmp/{post_id}/`. All prompts and outputs are cached for auditability.

### Question Types & Output Formats

| Type | Format | Example |
|------|--------|---------|
| Binary | `<probability>X%</probability>` | Yes/No questions |
| Numeric | `<percentiles>` with 11 values (5,10,20,...,95) | Continuous range |
| Discrete | Same as numeric (mapped to named categories) | Named buckets |
| Multiple Choice | `<probabilities>` summing to 100% | Named options |

### Caching

All intermediate data is cached in `tmp/{post_id}/`:
- `post.json` - Question data
- `research.json` - Research output
- `news.json` - News items
- `inputs/` - Prompts sent to LLMs
- `outputs/` - Raw LLM responses
- `forecasts/` - Parsed forecast JSON
- `consensus/` - Final consensus data

### Required Environment Variables

```
ANTHROPIC_API_KEY
OPEN_ROUTER_API_KEY
PERPLEXITY_API_KEY
ASKNEWS_API_KEY
METACULUS_BOT_API_TOKEN
METACULUS_BOT_ID
```
