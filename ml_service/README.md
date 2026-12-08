# ml_service

The Python part of Medicaid Claims Checker: training the planned ML Models.
Python only trains (decided 2026-12-07): it writes each provider's score and
reasons to the database, and the rules engine applies them to each claim. The plan, its phases
and its guardrails are in [ML_PLAN.md](../docs/ML_PLAN.md).

**Status:** ML Phase 1 (data in place) done 2026-12-05; Phase 2
(BillingPatternAnomalyModel) under way: steps 1–4 built, version 1 saved (step 6), step 5 round 2 done.
Nothing here runs with the app, so `scripts/start.sh` does not start anything here.

## Setup

One [uv](https://docs.astral.sh/uv/) project, on uv's own Python 3.12 (pinned
in `.python-version`):

```bash
cd ml_service
uv sync           # creates .venv with the pinned dependencies (uv.lock)
uv run pytest     # the tests
```

If a pyenv or other virtualenv is active, uv warns that `VIRTUAL_ENV` doesn't
match and uses `.venv` anyway; `unset VIRTUAL_ENV` silences it.

## The database

The web app owns every table (Ecto migrations); this code reads and writes
rows and never changes the schema. It connects with `ML_DATABASE_URL`,
defaulting to the development database with the web app's own login. It gets
its own limited login before any real data
([decision 3](../docs/ML_PLAN.md#decisions-on-the-database)).

The tests use `medicaid_claims_checker_test`, and roll back what they write.
The database test is skipped if that database is not reachable.

## Phase 1: data in place

| Command | What it does |
|---|---|
| `uv run claims-ml-download` | Shows the size and date of the HHS *Medicaid Provider Spending* file (Parquet, 3.07 GB for the 2026-02-09 release). Downloads nothing. |
| `uv run claims-ml-download --yes` | Downloads it to `data/medicaid-provider-spending.parquet`, resuming if interrupted, checks the size, and writes a `.json` manifest beside it (source, release, size, SHA-256, date). |
| `uv run claims-ml-coverage` | The coverage report: how many spending-data provider IDs are valid NPIs and are in `nppes_providers`, and how many LEIE entries can be joined and appear in the spending data before their exclusion. Writes `data/reports/coverage-<date>.md`. Counts and totals only; it names no provider. |

## Phase 2: BillingPatternAnomalyModel

| Command | What it does |
|---|---|
| `uv run claims-ml-features [--year 2023]` | One row per billing provider for the year: its peer group (NPPES taxonomy, person or organisation, in its state; or nationwide when the state has fewer than 30), whether it is assessed and if not why, and the features (patients, lines per patient, price vs peers, busiest month vs typical, distinct codes, top-code share, tenure). Writes `data/features/billing-<year>.parquet` and `data/reports/features-<year>.md`. About 80 s. Default 2023: 2024 is preliminary. |
| `uv run claims-ml-baseline [--year 2023]` | The percentile baseline: each feature ranked within the provider's peer group, a score (mean of the two highest percentiles, size counted once) and the reasons at or above the 95th percentile. Reads the features file; writes `data/features/baseline-<year>.parquet` and `data/reports/baseline-<year>.md`. About 1 s. |
| `uv run claims-ml-anomaly [--year 2023]` | Trains the Isolation Forest (fixed seed) on peer-relative inputs and scores every assessed provider, with reasons; compares it with the baseline. Writes `artifacts/billing-anomaly-<year>.joblib` (+ `.json`), `data/features/anomaly-<year>.parquet` and `data/reports/anomaly-<year>.md`. About 10 s. An experiment until step 6 saves version 1. |
| `uv run claims-ml-evaluate [--year 2023] [--earlier 2022]` | Step 4: the model's top 25 (named from NPPES), the LEIE check (do providers excluded after the year rank high?), stability (the earlier year's model scoring the later year) and model vs baseline. Needs both years' features, baseline and anomaly files. Writes `data/reports/evaluation-<year>.md`, which **names real providers**: it stays on this machine and is not shared, and `evaluation-<year>.json`, its numbers without names. About 10 s. |
| `uv run claims-ml-save-version --version N [--year 2023]` | Step 6: saves the year's trained model as version N: copies it to `artifacts/billing-pattern-anomaly-vN.joblib` (never overwriting), records the input files' hashes, settings, library versions and evaluation numbers in `artifacts/billing-pattern-anomaly-vN.json`, and inserts the `ml_model_versions` row as `candidate`. Refuses without a model card at `docs/models/billing-pattern-anomaly-vN.md`. |

The features and their limits are described at the top of
`src/claims_ml/features/billing.py`.

The LEIE is not downloaded here: the web app loads it into `leie_exclusions`
monthly, and this code reads that table.

`data/` and `artifacts/` are out of git.

## Layout

```
ml_service/
├── pyproject.toml, uv.lock, .python-version
├── src/claims_ml/
│   ├── sources/       download.py, coverage.py, db.py
│   ├── features/      billing.py, baseline.py
│   ├── models/        billing_anomaly.py
│   └── training/      evaluate.py, save_version.py
├── tests/
├── data/              downloads, features and reports (out of git)
└── artifacts/         trained model files and version records (out of git)

Model cards are in git, in [docs/models/](../docs/models/).
```

There is no scoring service: Phase 3 writes scores to `ml_provider_scores`,
and the web app and engine use them ([ML_PLAN.md](../docs/ML_PLAN.md#phase-3-scores-in-the-engine)). No LLM is
planned; `llm/` exists only if the optional LLM step is ever added
([ML_PLAN.md](../docs/ML_PLAN.md#the-optional-llm-step)).

## Related docs

Shared docs in [docs/](../docs/) that cover the ML work:

- [ML_PLAN.md](../docs/ML_PLAN.md): the models, data, phases, guardrails, and how scores reach the engine
- [DATABASE_ERD.md](../docs/DATABASE_ERD.md): `nppes_providers` and `leie_exclusions`, which Phase 1 reads
- [CLAIM_REVIEW.md](../docs/CLAIM_REVIEW.md): the BA decisions later models will learn from
