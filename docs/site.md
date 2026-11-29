# Analysis site

A static site for browsing the run store (see [run_store.md](run_store.md)):
one page per question showing the whole pipeline, and a list with
across-question summaries. It is built and viewed locally; nothing is hosted,
and the bucket stays private.

## Build and view

```bash
rake site          # sync, build, and serve on http://localhost:8080
rake site:tests    # the same, keeping test questions (578, 14333, 22427, 38880)
rake site:build    # sync and build into tmp/site/ without serving
```

- **Bucket:** taken from `--bucket`, else `RUN_STORE_BUCKET`, else the
  repository's `RUN_STORE_BUCKET` Actions variable, read with `gh variable get`.
  If you have `gh` logged in, nothing needs configuring.
- **Sync:** when a bucket is known, `aws s3 sync` copies `runs/` and
  `resolutions/` into `RUN_STORE_DIR` (default `tmp/run_store/`) first, using
  your own AWS credentials (`s3:GetObject`, `s3:ListBucket`). It only fetches
  new files. With no bucket, the site is built from what's already there.
- **Serving:** `--serve` uses a small built-in server (`lib/site_server.rb`,
  localhost only), so it needs no extra gem or Python. The page loads its data
  with `fetch()`, which browsers block over `file://`, so it has to be served.

`ruby site.rb --help` lists the options: `--[no-]sync`, `--bucket NAME`,
`-t`/`--include-tests`, `-s`/`--serve [PORT]` and `--out DIR`.

Inlining everything into one HTML file isn't practical: each run record holds
full news, research and seven LLM responses, so the data grows by a few
hundred KB per question. The index stays small and each question's data is
fetched only when you open it.

## What's built

`lib/site_builder.rb` reads every record and writes into the output
directory:

- `index.html`, `app.js`, `app.css`, copied from `site/`. Plain JavaScript
  with hand-drawn SVG charts: no dependencies, CDN or build step, so it works
  offline.
- `data/index.json`: one row per post (latest status, consensus, cost,
  resolution, Metaculus scores, prompt version).
- `data/posts/{post_id}.json`: the latest **submitted** run in full, a
  summary of every run (including failures), and the resolution.

Forecast values are normalized per type, as in run records: a probability
(binary), option → probability (multiple choice), or percentile → value with
string keys (numeric, discrete). The builder also derives:

- **Pooled revisions**: the mechanical baseline, recomputed from the parsed
  revision values by `Scoring.pooled_value` (`lib/scoring.rb`, the same pool
  the retro scores) with the extremization factor named in the run's
  recorded baseline text.
- **Community at forecast time**: from the question snapshot, as percentiles
  for numeric/discrete. Usually absent, since Metaculus hides it from the
  bot on our tournaments.
- **Outcome**: 1/0 (binary), the option label, or the number (`null` when a
  numeric question resolved out of bounds).
- **Cost**: the sum of `usage.cost` over research and all stages of the run.

## Views

**Question page** (`#/post/{post_id}`): resolution and Metaculus scores; a
type-aware chart of every forecaster's first forecast → revision, the pooled
baseline, consensus, community and final forecast, with the resolution
marked (dots for binary, P5–P95 / P20–P80 / P50 ranges for numeric and
discrete, stacked bars for multiple choice); tables of each forecaster's
move and of consensus against the baseline and community; the pipeline
(news, research, forecasts, revisions, consensus, submitted comment) with
each stage's model, serving host, cost, tokens and `prompt_version`,
expandable to its full text and model reasoning; the question text; and
the run history with links to the CI runs.

**List** (`#/`): filter by type, tournament, prompt version and resolution;
sortable table; totals; mean Metaculus scores and cost by type, tournament
and prompt version; and a calibration plot of the consensus on resolved
binary questions.

Scores are Metaculus's own (`score_data` from the resolution records) for the
final forecast. Per-stage scores (each forecaster, the pool, the consensus)
and whether revision and consensus beat plain pooling come from
`lib/scoring.rb`, which `ruby scores.rb` prints; showing them on the site is
a follow-up. Records are loaded through `RunStoreReader`
(`lib/run_store_reader.rb`), shared with the retro and `scores.rb`.

## Tests

`test/test_site_builder.rb` covers the data the builder writes. The front
end has no automated tests; check changes in a browser against a store that
has all four question types.
