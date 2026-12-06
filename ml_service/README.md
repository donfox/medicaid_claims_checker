# ml_service

The Python part of Medicaid Claims Checker: training the planned ML Models
and, later, the scoring service the rules engine calls. The plan, its phases
and its guardrails are in [ML_PLAN.md](../docs/ML_PLAN.md).

**Status:** ML Phase 1 (data in place), started 2026-12-05. There is no
scoring service yet, so `scripts/start.sh` does not start anything here.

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

The LEIE is not downloaded here: the web app loads it into `leie_exclusions`
monthly, and this code reads that table.

`data/` and `artifacts/` are out of git.

## Layout

```
ml_service/
├── pyproject.toml, uv.lock, .python-version
├── src/claims_ml/
│   └── data/          download.py, coverage.py, db.py
├── tests/
└── data/              downloads and reports (out of git)
```

Later phases add `features/`, `models/`, `training/`, `service/` and `llm/`
under `src/claims_ml/`, as laid out in
[ML_PLAN.md](../docs/ML_PLAN.md#where-things-live).

## Related docs

Shared docs in [docs/](../docs/) that cover the ML work:

- [ML_PLAN.md](../docs/ML_PLAN.md): the models, data, phases, guardrails and the engine's scorer contract
- [DATABASE_ERD.md](../docs/DATABASE_ERD.md): `nppes_providers` and `leie_exclusions`, which Phase 1 reads
- [CLAIM_REVIEW.md](../docs/CLAIM_REVIEW.md): the BA decisions later models will learn from
