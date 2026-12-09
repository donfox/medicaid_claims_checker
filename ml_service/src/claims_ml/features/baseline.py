"""Percentile baseline: each feature ranked within the provider's peer group.

ML Phase 2, step 2 (docs/ML_PLAN.md). Fully explainable: a reason reads
"paid_vs_peers at the 99.7th percentile of 207Q00000X FL". The Isolation
Forest (step 3) is kept only if it finds something this misses.

For each assessed provider and feature, the percentile is the share of its
peers below it, counting ties as half (so a value most peers share, such as
a top_code_share of 1.0 for single-code specialties, sits mid-table instead of at the top). A
feature that fewer than MIN_FEATURE_PEERS peers have a value for is not ranked. Peers
are the assessed providers in the peer group; a "<specialty> US" group is
every assessed provider with that specialty (taxonomy, person or org).

Each feature is read in the direction that would deserve a look (DIRECTION):
high for most, low for tenure (a new provider). A missing value has no
percentile and is never a reason.

baseline_score = the mean of the provider's two highest percentiles, so one
extreme feature alone ranks below two. Features in the same FAMILY count once
(the higher): patients and distinct_codes both measure size (correlation 0.77
in 2023), and counted separately they put 1,703 of the top 2,783 providers
there for being large and nothing else. reasons = features at or above
REASON_PERCENTILE, highest first.

Usage:  uv run claims-ml-baseline [--year 2023]
Reads data/features/billing-<year>.parquet (from claims-ml-features); writes
data/features/baseline-<year>.parquet and data/reports/baseline-<year>.md
(counts and distributions only).
"""

import argparse
from datetime import date
from pathlib import Path

import duckdb

from claims_ml.sources.coverage import REPORTS_DIR, pct
from claims_ml.features.billing import FEATURES, FEATURES_DIR

# "high": a high value deserves a look; "low": a low one does.
DIRECTION = {
    "patients": "high",
    "lines_vs_peers": "high",
    "paid_vs_peers": "high",
    "max_code_price_ratio": "high",
    "peak_month_ratio": "high",
    "distinct_codes": "high",
    "top_code_share": "high",
    "tenure_years": "low",
}
assert set(DIRECTION) == set(FEATURES)

# Features that measure the same thing count once in baseline_score.
FAMILY = {f: f for f in FEATURES} | {"patients": "size", "distinct_codes": "size",
                                     "paid_vs_peers": "price", "max_code_price_ratio": "price"}

REASON_PERCENTILE = 0.95
MIN_FEATURE_PEERS = 10  # peers with a value for the feature, to rank it at all


def percentiles(con: duckdb.DuckDBPyConnection) -> None:
    """Table pct_long: (npi, feature, value, percentile, peers) for assessed providers."""
    unpivot = " UNION ALL ".join(
        f"""SELECT npi, specialty, state, peer_group LIKE '% US' AS national, '{f}' AS feature,
                   {f}::DOUBLE AS value,
                   {'-' if DIRECTION[f] == 'low' else ''}{f}::DOUBLE AS v
            FROM features WHERE not_assessed IS NULL AND {f} IS NOT NULL"""
        for f in FEATURES
    )
    # Mid-rank percentile: (peers below + half the peers tied) / peers.
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE pct_long AS
            WITH long AS ({unpivot}),
            ranked AS (
              SELECT *,
                     (rank() OVER s - 1 + (count(*) OVER st - 1) / 2.0) / nullif(count(*) OVER sa - 1, 0) AS p_state,
                     count(*) OVER sa AS n_state,
                     (rank() OVER u - 1 + (count(*) OVER ut - 1) / 2.0) / nullif(count(*) OVER ua - 1, 0) AS p_us,
                     count(*) OVER ua AS n_us
              FROM long
              WINDOW s AS (PARTITION BY specialty, state, feature ORDER BY v),
                     st AS (PARTITION BY specialty, state, feature, v),
                     sa AS (PARTITION BY specialty, state, feature),
                     u AS (PARTITION BY specialty, feature ORDER BY v),
                     ut AS (PARTITION BY specialty, feature, v),
                     ua AS (PARTITION BY specialty, feature)
            )
            SELECT npi, feature, value,
                   CASE WHEN national THEN p_us ELSE p_state END AS percentile,
                   CASE WHEN national THEN n_us ELSE n_state END AS peers
            FROM ranked
            WHERE (CASE WHEN national THEN n_us ELSE n_state END) >= {MIN_FEATURE_PEERS}"""
    )


def score(con: duckdb.DuckDBPyConnection) -> None:
    """Table baseline: one row per assessed provider, its score, reasons and percentiles."""
    wide = ", ".join(
        f"max(percentile) FILTER (WHERE feature = '{f}') AS pct_{f}" for f in FEATURES
    )
    family_case = "CASE feature " + " ".join(
        f"WHEN '{f}' THEN '{fam}'" for f, fam in FAMILY.items()
    ) + " END"
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE baseline AS
            WITH fam AS (
              SELECT npi, {family_case} AS family, max(percentile) AS percentile
              FROM pct_long GROUP BY ALL
            ),
            top2 AS (
              SELECT npi, avg(percentile) AS baseline_score FROM (
                SELECT npi, percentile,
                       row_number() OVER (PARTITION BY npi ORDER BY percentile DESC) AS r
                FROM fam) WHERE r <= 2
              GROUP BY npi
            ),
            reasons AS (
              SELECT npi,
                     list(struct_pack(feature, value, percentile, peers) ORDER BY percentile DESC)
                       AS reasons
              FROM pct_long WHERE percentile >= {REASON_PERCENTILE}
              GROUP BY npi
            ),
            wide AS (SELECT npi, {wide} FROM pct_long GROUP BY npi)
            SELECT f.npi, f.year, f.peer_group, t.baseline_score,
                   coalesce(r.reasons, []) AS reasons, w.* EXCLUDE (npi)
            FROM features f
            JOIN top2 t USING (npi) JOIN wide w USING (npi) LEFT JOIN reasons r USING (npi)
            WHERE f.not_assessed IS NULL
            ORDER BY t.baseline_score DESC, f.npi"""
    )


def build(con: duckdb.DuckDBPyConnection, features_path: Path) -> None:
    con.execute(f"CREATE OR REPLACE TEMP TABLE features AS SELECT * FROM read_parquet('{features_path}')")
    percentiles(con)
    score(con)


def render(con: duckdb.DuckDBPyConnection, year: int, out_path: Path) -> str:
    assessed, with_reason, top_1pct_cut = con.execute(
        """SELECT count(*), count(*) FILTER (WHERE len(reasons) > 0),
                  quantile_disc(baseline_score, 0.99)
           FROM baseline"""
    ).fetchone()
    by_reasons = con.execute(
        "SELECT len(reasons) AS n, count(*) FROM baseline GROUP BY 1 ORDER BY 1"
    ).fetchall()
    per_feature = con.execute(
        f"""WITH top AS (SELECT * FROM baseline ORDER BY baseline_score DESC, npi
                         LIMIT greatest(1, (SELECT count(*) FROM baseline) // 100))
            SELECT r.feature, count(*) FILTER (WHERE r.percentile >= 0.99),
                   (SELECT count(*) FROM pct_long p WHERE p.feature = r.feature AND p.percentile >= 0.99)
            FROM top, unnest(reasons) AS u(r)
            GROUP BY r.feature ORDER BY 2 DESC"""
    ).fetchall()
    n_top = max(1, assessed // 100)

    out = [
        f"# Percentile baseline, {year}",
        "",
        f"Built {date.today().isoformat()} from `billing-{year}.parquet`. Counts only; no provider "
        f"is named. The per-provider file is `{out_path.name}` (out of git).",
        "",
        "Each feature is ranked within the provider's peer group, in the direction that would "
        "deserve a look (high for all but tenure, where new is the end that counts). "
        "The score is the mean of a provider's two highest percentiles, with patients and "
        "distinct_codes counting once between them (both measure size).",
        "",
        f"- {assessed:,} assessed providers; {with_reason:,} ({pct(with_reason, assessed)}) have at least one "
        f"feature at or above the {REASON_PERCENTILE * 100:.0f}th percentile",
        f"- The top 1% ({n_top:,} providers) score {top_1pct_cut:.4f} or more",
        "",
        f"| Features at or above the {REASON_PERCENTILE * 100:.0f}th percentile | Providers |",
        "|---:|---:|",
    ]
    out += [f"| {n} | {c:,} |" for n, c in by_reasons]
    out += [
        "",
        "## Which features put providers in the top 1%",
        "",
        "| Feature | Direction | Top-1% providers at its 99th percentile or more | All providers there |",
        "|---|---|---:|---:|",
    ]
    out += [f"| {f} | {DIRECTION[f]} | {n:,} | {total:,} |" for f, n, total in per_feature]
    out += [
        "",
        "Some of these will be legitimate (specialty clinics, very sick patients, large "
        "organizations). Step 4's top-25 review and LEIE check test that.",
        "",
    ]
    return "\n".join(out)


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description="Rank each provider's features within its peer group")
    parser.add_argument("--year", type=int, default=2023)
    args = parser.parse_args(argv)
    features_path = FEATURES_DIR / f"billing-{args.year}.parquet"
    if not features_path.exists():
        raise SystemExit(f"{features_path} not found. Build it first: uv run claims-ml-features --year {args.year}")

    con = duckdb.connect()
    print(f"Ranking {args.year} features ...", flush=True)
    build(con, features_path)
    out_path = FEATURES_DIR / f"baseline-{args.year}.parquet"
    con.execute(f"COPY baseline TO '{out_path}' (FORMAT parquet)")
    report = render(con, args.year, out_path)
    REPORTS_DIR.mkdir(parents=True, exist_ok=True)
    report_path = REPORTS_DIR / f"baseline-{args.year}.md"
    report_path.write_text(report)
    print()
    print(report)
    print(f"Baseline: {out_path}\nReport:   {report_path}")


if __name__ == "__main__":
    main()
