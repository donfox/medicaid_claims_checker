"""BillingPatternAnomalyModel: an Isolation Forest on peer-relative features.

ML Phase 2, step 3 (docs/ML_PLAN.md). One model for all providers; each input
says how far the provider is from its own peer group, so the model never sees
the specialty or state itself.

Inputs, for each assessed provider:

- For each feature, a robust z-score within the peer group (the same peers as
  the baseline): (value - peer median) / peer spread, where the spread is
  1.4826 x the median absolute deviation, or the standard deviation when that
  is 0, and never less than MIN_SPREAD. Counts and ratios are compared on a
  log scale, so 10x the peers is as far as 1/10th. The floor matters where
  peers pile up on one value, as many do at exactly 1.0 lines per patient.
- tenure_years (RANK_FEATURES) is compared by rank instead: its baseline
  percentile turned into a z-score (inverse normal), so the newest 1% sit at
  about 2.3 and none above 3.1. NPPES dates pile up at 2005 and a quarter of
  providers are under 7.5 years, so as a robust z-score it made 12% of all
  providers "3+ spreads new" (one at 80) and led the top 1%. Being new is a
  risk signal, not an unusual billing pattern: it can add to a score, not
  lead it.
- Read in the baseline's direction and cut at 0: a low price or an old
  provider is not unusual here, only the end that deserves a look.
- patients and distinct_codes count once, as "size" (their larger z-score),
  as in the baseline; so do paid_vs_peers and max_code_price_ratio, as "price".
- A missing value (no visit share, no priced codes) is 0: like the peers.

The Isolation Forest (scikit-learn, fixed seed) isolates providers with an
unusual combination of these. anomaly_score is its score (higher = more
unusual); ml_score is that score's rank among all assessed providers, 0 to 1.
It is not a probability. Reasons are the inputs furthest from the peers,
those at REASON_Z or more, largest first.

Usage:  uv run claims-ml-anomaly [--year 2023]
Reads data/features/billing-<year>.parquet and baseline-<year>.parquet; writes
artifacts/billing-anomaly-<year>.joblib (+ .json), data/features/anomaly-<year>.parquet
and data/reports/anomaly-<year>.md (counts only).
"""

import argparse
import json
from datetime import date
from pathlib import Path

import duckdb
import joblib
import numpy as np
import sklearn
from scipy.special import ndtri
from sklearn.ensemble import IsolationForest

from claims_ml.sources.coverage import REPORTS_DIR, pct
from claims_ml.sources.download import DATA_DIR

from claims_ml.features import baseline
from claims_ml.features.baseline import DIRECTION, FAMILY
from claims_ml.features.billing import FEATURES, FEATURES_DIR

MODEL_NAME = "BillingPatternAnomalyModel"
ARTIFACTS_DIR = DATA_DIR.parent / "artifacts"

SEED = 20261207
N_TREES = 300
REASON_Z = 3.0

LOG_SCALE = {"patients", "lines_vs_peers", "paid_vs_peers", "max_code_price_ratio",
             "peak_month_ratio", "distinct_codes"}

# Compared by rank within the peer group, not by distance (see above).
RANK_FEATURES = {"tenure_years"}
RANK_CLIP = 0.999  # percentile cap before the inverse normal: z at most 3.09

# The smallest spread used: a smaller difference never counts as large.
# ln(1.25) for log-scale features (about 25%), 5 points for shares.
MIN_SPREAD = {f: 0.223 for f in LOG_SCALE} | {"top_code_share": 0.05}
assert set(MIN_SPREAD) | RANK_FEATURES == set(FEATURES)

# One model input per family: size and price are one input each, every other feature its own.
INPUTS = list(dict.fromkeys(FAMILY[f] for f in FEATURES))


def robust_z(con: duckdb.DuckDBPyConnection) -> None:
    """Table z_long: (npi, feature, z) for assessed providers, direction-aligned, cut at 0."""
    parts = []
    for f in FEATURES:
        if f in RANK_FEATURES:
            continue
        x = f"ln(greatest({f}, 1e-9))" if f in LOG_SCALE else f"{f}::DOUBLE"
        sign = "-" if DIRECTION[f] == "low" else ""
        parts.append(
            f"""SELECT npi, specialty, state, peer_group LIKE '% US' AS national,
                       '{f}' AS feature, {sign}({x}) AS x, {MIN_SPREAD[f]} AS min_spread
                FROM features WHERE not_assessed IS NULL AND {f} IS NOT NULL"""
        )
    # Peer median, MAD and standard deviation for state groups (st) and
    # specialty-nationwide groups (us); each provider uses its own kind.
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE z_long AS
            WITH long AS ({' UNION ALL '.join(parts)}),
            st0 AS (SELECT specialty, state, feature, median(x) AS med, stddev_pop(x) AS sd
                    FROM long GROUP BY ALL),
            st AS (SELECT st0.specialty, st0.state, st0.feature, any_value(st0.med) AS med,
                          any_value(st0.sd) AS sd, median(abs(l.x - st0.med)) AS mad
                   FROM st0 JOIN long l USING (specialty, state, feature)
                   GROUP BY ALL),
            us0 AS (SELECT specialty, feature, median(x) AS med, stddev_pop(x) AS sd
                    FROM long GROUP BY ALL),
            us AS (SELECT us0.specialty, us0.feature, any_value(us0.med) AS med,
                          any_value(us0.sd) AS sd, median(abs(l.x - us0.med)) AS mad
                   FROM us0 JOIN long l USING (specialty, feature)
                   GROUP BY ALL),
            dev AS (
              SELECT l.npi, l.feature, l.x, l.min_spread,
                     CASE WHEN l.national THEN us.med ELSE st.med END AS med,
                     CASE WHEN l.national THEN us.mad ELSE st.mad END AS mad,
                     CASE WHEN l.national THEN us.sd ELSE st.sd END AS sd
              FROM long l
              JOIN st USING (specialty, state, feature)
              JOIN us USING (specialty, feature)
            )
            SELECT npi, feature,
                   greatest(0, (x - med) / greatest(coalesce(nullif(1.4826 * mad, 0), sd, 0), min_spread)) AS z
            FROM dev"""
    )
    baseline.percentiles(con)  # table pct_long, direction-aligned already
    for f in sorted(RANK_FEATURES):
        data = con.execute(
            "SELECT npi, percentile FROM pct_long WHERE feature = ?", [f]
        ).fetchnumpy()
        z = np.maximum(0.0, ndtri(np.clip(data["percentile"].astype(float), 1 - RANK_CLIP, RANK_CLIP)))
        con.register("rank_z", {"npi": data["npi"], "z": z})
        con.execute(f"INSERT INTO z_long SELECT npi, '{f}', z FROM rank_z")
        con.unregister("rank_z")


def inputs(con: duckdb.DuckDBPyConnection) -> tuple[np.ndarray, np.ndarray]:
    """Table inputs (npi, one column per INPUTS, reasons); returns its NPIs and input matrix."""
    family_case = "CASE feature " + " ".join(f"WHEN '{f}' THEN '{fam}'" for f, fam in FAMILY.items()) + " END"
    cols = ", ".join(
        f"coalesce(max(z.z) FILTER (WHERE z.family = '{i}'), 0) AS \"z_{i}\"" for i in INPUTS
    )
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE inputs AS
            WITH z AS (SELECT *, {family_case} AS family FROM z_long)
            SELECT f.npi, f.year, {cols},
                   coalesce(list(struct_pack(feature := z.feature, z := z.z) ORDER BY z.z DESC, z.feature)
                            FILTER (WHERE z.z >= {REASON_Z}), []) AS reasons
            FROM features f LEFT JOIN z USING (npi)
            WHERE f.not_assessed IS NULL
            GROUP BY f.npi, f.year ORDER BY f.npi"""
    )
    data = con.execute("SELECT * EXCLUDE (year, reasons) FROM inputs ORDER BY npi").fetchnumpy()
    x = np.column_stack([data[f"z_{i}"] for i in INPUTS]).astype(float)
    return data["npi"], x


def train(x: np.ndarray) -> IsolationForest:
    model = IsolationForest(n_estimators=N_TREES, random_state=SEED, n_jobs=-1)
    model.fit(x)
    return model


def score(con: duckdb.DuckDBPyConnection, model: IsolationForest, npis, x) -> None:
    """Table anomaly: inputs plus anomaly_score and ml_score."""
    raw = -model.score_samples(x)  # higher = more unusual
    con.register("raw_scores", {"npi": np.asarray(npis, dtype=object), "anomaly_score": raw})
    con.execute(
        """CREATE OR REPLACE TEMP TABLE anomaly AS
           SELECT i.npi, i.year, r.anomaly_score,
                  (rank() OVER (ORDER BY r.anomaly_score) - 1)
                    / greatest(count(*) OVER () - 1, 1) AS ml_score,
                  i.reasons, i.* EXCLUDE (npi, year, reasons)
           FROM inputs i JOIN raw_scores r USING (npi)"""
    )
    con.unregister("raw_scores")


def prepare(con: duckdb.DuckDBPyConnection, features_path: Path) -> tuple[np.ndarray, np.ndarray]:
    """Tables features, z_long and inputs for one year's features file; returns NPIs and inputs."""
    con.execute(f"CREATE OR REPLACE TEMP TABLE features AS SELECT * FROM read_parquet('{features_path}')")
    robust_z(con)
    return inputs(con)


def build(con: duckdb.DuckDBPyConnection, features_path: Path) -> IsolationForest:
    npis, x = prepare(con, features_path)
    model = train(x)
    score(con, model, npis, x)
    return model


# ── Report ───────────────────────────────────────────────────────────────────


def compare_with_baseline(con: duckdb.DuckDBPyConnection, baseline_path: Path) -> dict:
    con.execute(f"CREATE OR REPLACE TEMP TABLE baseline AS SELECT * FROM read_parquet('{baseline_path}')")
    n = con.execute("SELECT count(*) FROM anomaly").fetchone()[0]
    top = max(1, n // 100)
    both, model_only_not_top5 = con.execute(
        f"""WITH m AS (SELECT npi FROM anomaly ORDER BY ml_score DESC LIMIT {top}),
                 b AS (SELECT npi, row_number() OVER (ORDER BY baseline_score DESC, npi) AS r FROM baseline)
            SELECT count(*) FILTER (WHERE b.r <= {top}),
                   count(*) FILTER (WHERE b.r > {n // 20})
            FROM m JOIN b USING (npi)"""
    ).fetchone()
    corr = con.execute(
        "SELECT corr(a.ml_score, b.baseline_score) FROM anomaly a JOIN baseline b USING (npi)"
    ).fetchone()[0]
    return {"n": n, "top": top, "both": both, "model_only_not_top5": model_only_not_top5, "corr": corr}


def render(con: duckdb.DuckDBPyConnection, year: int, cmp: dict, artifact: Path) -> str:
    n, top = cmp["n"], cmp["top"]
    drivers = con.execute(
        f"""WITH t AS (SELECT * FROM anomaly ORDER BY ml_score DESC LIMIT {top})
            SELECT r.feature, count(*), median(r.z) FROM t, unnest(reasons) AS u(r)
            GROUP BY 1 ORDER BY 2 DESC"""
    ).fetchall()
    n_reasons = con.execute(
        f"""WITH t AS (SELECT * FROM anomaly ORDER BY ml_score DESC LIMIT {top})
            SELECT len(reasons) AS k, count(*) FROM t GROUP BY 1 ORDER BY 1"""
    ).fetchall()
    out = [
        f"# {MODEL_NAME}, {year} (Isolation Forest)",
        "",
        f"Trained {date.today().isoformat()} on {n:,} assessed providers; model file "
        f"`{artifact.name}` (out of git), seed {SEED}, {N_TREES} trees, scikit-learn {sklearn.__version__}. "
        "Counts only; no provider is named.",
        "",
        f"Inputs: {', '.join(INPUTS)}, each as a robust z-score within the peer group, only in the "
        "direction that deserves a look. `ml_score` is the rank of the model's score (0 to 1), not a probability.",
        "",
        "## Against the percentile baseline",
        "",
        f"- Correlation between the two scores: {cmp['corr']:.2f}",
        f"- Of the model's top 1% ({top:,} providers), {cmp['both']:,} ({pct(cmp['both'], top)}) are also in "
        f"the baseline's top 1%",
        f"- {cmp['model_only_not_top5']:,} ({pct(cmp['model_only_not_top5'], top)}) are not even in the "
        "baseline's top 5%: what the model finds that the percentiles miss, to be checked in step 4",
        "",
        f"## What puts providers in the model's top 1% (inputs {REASON_Z:.0f}+ spreads from the peers)",
        "",
        "| Feature | Top-1% providers | Median distance (spreads) |",
        "|---|---:|---:|",
    ]
    out += [f"| {f} | {c:,} | {m:.1f} |" for f, c, m in drivers]
    out += ["", "| Reasons per top-1% provider | Providers |", "|---:|---:|"]
    out += [f"| {k} | {c:,} |" for k, c in n_reasons]
    out += [
        "",
        f"A provider with 0 reasons has no input {REASON_Z:.0f}+ spreads out: the model ranks it high "
        "for a combination of moderately unusual inputs, which the percentile baseline cannot see. "
        f"Tenure is compared by rank and stops at {float(ndtri(RANK_CLIP)):.2f}, so it is a reason only "
        "for the newest 0.1% of a peer group.",
        "",
    ]
    return "\n".join(out)


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description=f"Train {MODEL_NAME} for one year")
    parser.add_argument("--year", type=int, default=2023)
    args = parser.parse_args(argv)
    features_path = FEATURES_DIR / f"billing-{args.year}.parquet"
    baseline_path = FEATURES_DIR / f"baseline-{args.year}.parquet"
    for p, cmd in [(features_path, "claims-ml-features"), (baseline_path, "claims-ml-baseline")]:
        if not p.exists():
            raise SystemExit(f"{p} not found. Build it first: uv run {cmd} --year {args.year}")

    con = duckdb.connect()
    print(f"Training on {args.year} ...", flush=True)
    model = build(con, features_path)

    ARTIFACTS_DIR.mkdir(parents=True, exist_ok=True)
    artifact = ARTIFACTS_DIR / f"billing-anomaly-{args.year}.joblib"
    joblib.dump(model, artifact)
    artifact.with_suffix(".json").write_text(json.dumps({
        "model": MODEL_NAME, "year": args.year, "inputs": INPUTS, "seed": SEED, "trees": N_TREES,
        "scikit_learn": sklearn.__version__, "features_file": features_path.name,
        "trained_on": date.today().isoformat(), "status": "experiment (not a version yet)",
    }, indent=2) + "\n")
    out_path = FEATURES_DIR / f"anomaly-{args.year}.parquet"
    con.execute(f"COPY (SELECT * FROM anomaly ORDER BY ml_score DESC) TO '{out_path}' (FORMAT parquet)")

    report = render(con, args.year, compare_with_baseline(con, baseline_path), artifact)
    report_path = REPORTS_DIR / f"anomaly-{args.year}.md"
    report_path.write_text(report)
    print()
    print(report)
    print(f"Model:  {artifact}\nScores: {out_path}\nReport: {report_path}")


if __name__ == "__main__":
    main()
