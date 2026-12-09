"""Evaluation of BillingPatternAnomalyModel against the percentile baseline.

ML Phase 2, step 4 (docs/ML_PLAN.md). Four checks, each run on the model and
on the baseline, so step 4's last question can be answered: does the
Isolation Forest find something the percentiles miss?

1. Top 25: the model's 25 highest-scoring providers in the later year, named
   from NPPES, with their reasons (value against the peer median), their
   baseline rank, whether they were also in the top 1% the year before, and
   any LEIE entry. For review: some will be legitimate.
2. LEIE check: providers excluded on the LEIE *after* the year scored should
   rank higher than average, although no score ever saw the LEIE. Measured as
   AUC (the chance that such a provider outranks an ordinary one; 0.5 = no
   better than chance) with a bootstrap 95% range, and how many land in the
   top 1% and 5%. Providers whose earliest exclusion is on or before the
   year's end are left out of both groups: they were already excluded.
   Recorded NPIs are the main test; name-matched NPIs are shown apart, as
   they include namesakes. Billing-related exclusion types are shown apart
   from the rest (licence, patient abuse, drugs, student loans ...).
3. Stability: the earlier year's model scores the later year's providers
   ("train on the earlier year and score the later one"), compared with the
   later year's own model; and how many of the earlier year's top 1% are in
   the later year's top 1% and 5% again (repeat outliers).
4. Model vs baseline: the top 1% split into found by both, model only and
   baseline only, with LEIE rates and repeat rates for each part.

"Top 1%" means a mid-rank percentile of 0.99 or more, so ties (the baseline
has many) are all in or all out.

Wording: the report describes unusual billing patterns, never wrongdoing.
It names real providers, so it stays in data/reports/ (out of git) and is not
shared outside the development environment.

Usage:  uv run claims-ml-evaluate [--year 2023] [--earlier 2022]
Needs, for both years, the features, baseline and anomaly files and the
model file (claims-ml-features, -baseline, -anomaly). Reads NPPES names and
the LEIE from Postgres. Writes data/reports/evaluation-<year>.md (names providers) and
evaluation-<year>.json (aggregate numbers only, for the version record).
"""

import argparse
import json
import math
from datetime import date

import duckdb
import joblib
import numpy as np

from claims_ml.sources import db
from claims_ml.sources.coverage import REPORTS_DIR, pct
from claims_ml.features.billing import FEATURES, FEATURES_DIR
from claims_ml.models import billing_anomaly as ba

TOP_N = 25
BOOTSTRAP = 2000
SEED = 20261207

# LEIE exclusion types about billing or program fraud; the rest are licence,
# patient abuse, controlled substances, default and other reasons.
BILLING_TYPES = ("1128a1", "1128a3", "1128b1", "1128b2", "1128b6", "1128b7",
                 "1128Aa", "BRCH SA", "BRCH CIA")

SCORES = {"model": "ml_score", "baseline": "baseline_score"}


# ── Inputs ───────────────────────────────────────────────────────────────────


def load_year(con: duckdb.DuckDBPyConnection, year: int) -> None:
    """Tables f<year>, b<year>, a<year> and s<year> (one row per assessed provider, both scores
    as mid-rank percentiles)."""
    for t, name in [("f", "billing"), ("b", "baseline"), ("a", "anomaly")]:
        path = FEATURES_DIR / f"{name}-{year}.parquet"
        con.execute(f"CREATE OR REPLACE TEMP TABLE {t}{year} AS SELECT * FROM read_parquet('{path}')")
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE s{year} AS
            SELECT a.npi, a.ml_score, b.baseline_score FROM a{year} a JOIN b{year} b USING (npi)"""
    )
    midrank(con, f"s{year}", list(SCORES.values()))


def midrank(con: duckdb.DuckDBPyConnection, table: str, cols: list[str]) -> None:
    """Add <col>_pct to table: mid-rank percentile 0..1, ties sharing their average rank."""
    for c in cols:
        con.execute(f"ALTER TABLE {table} ADD COLUMN IF NOT EXISTS {c}_pct DOUBLE")
        con.execute(
            f"""UPDATE {table} t SET {c}_pct = r.p FROM (
                  SELECT npi, (rank() OVER (ORDER BY {c}) - 1
                               + (count(*) OVER (PARTITION BY {c}) - 1) / 2.0)
                              / greatest(count(*) OVER () - 1, 1) AS p
                  FROM {table}) r
                WHERE t.npi = r.npi"""
        )


def leie_rows(pg) -> list[tuple]:
    """(npi, source, exclusion_date, exclusion_type) for LEIE entries with an NPI or a name match."""
    with pg.cursor() as cur:
        cur.execute(
            """SELECT coalesce(npi, matched_npi),
                      CASE WHEN npi IS NOT NULL THEN 'recorded' ELSE 'name_match' END,
                      exclusion_date, exclusion_type
               FROM leie_exclusions WHERE npi IS NOT NULL OR matched_npi IS NOT NULL"""
        )
        rows = cur.fetchall()
        pg.rollback()
        return rows


def load_leie(con: duckdb.DuckDBPyConnection, rows) -> None:
    """Table leie: one row per NPI, its earliest exclusion and that entry's type.

    An NPI recorded on any entry counts as recorded."""
    con.execute(
        "CREATE OR REPLACE TEMP TABLE leie_raw (npi VARCHAR, source VARCHAR, excluded DATE, type VARCHAR)"
    )
    if rows:
        con.executemany("INSERT INTO leie_raw VALUES (?, ?, ?, ?)", rows)
    con.execute(
        """CREATE OR REPLACE TEMP TABLE leie AS
           SELECT npi, max(source) FILTER (WHERE source = 'recorded') IS NOT NULL AS recorded,
                  min(excluded) AS excluded, arg_min(type, excluded) AS type
           FROM leie_raw GROUP BY npi"""
    )


def nppes_names(pg, npis: list[str]) -> dict[str, tuple]:
    """npi -> (name, credential, entity_type)."""
    with pg.cursor() as cur:
        cur.execute(
            "SELECT npi, provider_name, credential, entity_type FROM nppes_providers WHERE npi = ANY(%s)",
            [npis],
        )
        rows = cur.fetchall()
        pg.rollback()
    return {r[0]: r[1:] for r in rows}


# ── 2. LEIE check ────────────────────────────────────────────────────────────


def leie_labels(con: duckdb.DuckDBPyConnection, year: int, recorded: bool, billing_only: bool | None) -> None:
    """Table lab: assessed providers of the year, label 1 if excluded after the year and in this
    group, 0 if never on the LEIE. Everyone else (already excluded, or excluded later but in
    another group) is left out, so the comparison is always with providers never excluded."""
    cond = "l.recorded" if recorded else "NOT l.recorded"
    types = ", ".join(f"'{t}'" for t in BILLING_TYPES)
    if billing_only is True:
        cond += f" AND l.type IN ({types})"
    elif billing_only is False:
        cond += f" AND l.type NOT IN ({types})"
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE lab AS
            SELECT s.*, (l.npi IS NOT NULL)::INTEGER AS label
            FROM s{year} s LEFT JOIN leie l USING (npi)
            WHERE l.npi IS NULL OR (l.excluded > DATE '{year}-12-31' AND {cond})"""
    )


def auc_with_range(pos_pct: np.ndarray, rng: np.random.Generator) -> tuple[float, float, float]:
    """AUC from positives' mid-rank percentiles, with a bootstrap 95% range over the positives.

    With a few hundred positives among ~270,000 providers, a positive's
    percentile is (almost exactly) the share of ordinary providers it outranks."""
    if len(pos_pct) == 0:
        return float("nan"), float("nan"), float("nan")
    boots = rng.choice(pos_pct, size=(BOOTSTRAP, len(pos_pct)), replace=True).mean(axis=1)
    return float(pos_pct.mean()), float(np.quantile(boots, 0.025)), float(np.quantile(boots, 0.975))


def leie_check(con: duckdb.DuckDBPyConnection, year: int, rng: np.random.Generator,
               recorded: bool = True, billing_only: bool | None = None) -> dict:
    leie_labels(con, year, recorded, billing_only)
    n, pos = con.execute("SELECT count(*), sum(label) FROM lab").fetchall()[0]
    out = {"n": n, "pos": int(pos or 0)}
    for name, col in SCORES.items():
        p = con.execute(f"SELECT {col}_pct FROM lab WHERE label = 1").fetchnumpy()[f"{col}_pct"]
        auc, lo, hi = auc_with_range(np.asarray(p, dtype=float), rng)
        t1, t5, n1, n5 = con.execute(
            f"""SELECT count(*) FILTER (WHERE label = 1 AND {col}_pct >= 0.99),
                       count(*) FILTER (WHERE label = 1 AND {col}_pct >= 0.95),
                       count(*) FILTER (WHERE {col}_pct >= 0.99),
                       count(*) FILTER (WHERE {col}_pct >= 0.95)
                FROM lab"""
        ).fetchall()[0]
        out[name] = {"auc": auc, "lo": lo, "hi": hi, "top1": t1, "top5": t5,
                     "exp1": out["pos"] * n1 / n if n else 0, "exp5": out["pos"] * n5 / n if n else 0}
    return out


# ── 3. Stability ─────────────────────────────────────────────────────────────


def cross_year_scores(earlier: int, later: int) -> tuple[np.ndarray, np.ndarray]:
    """The earlier year's saved model scoring the later year's providers: (npis, raw scores)."""
    model = joblib.load(ba.ARTIFACTS_DIR / f"billing-anomaly-{earlier}.joblib")
    side = duckdb.connect()
    npis, x = ba.prepare(side, FEATURES_DIR / f"billing-{later}.parquet")
    side.close()
    return np.asarray(npis, dtype=object), -model.score_samples(x)


def stability(con: duckdb.DuckDBPyConnection, earlier: int, later: int) -> dict:
    npis, raw = cross_year_scores(earlier, later)
    con.register("cross_raw", {"npi": npis, "cross_score": raw})
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE cross_s AS
            SELECT s.npi, s.ml_score, c.cross_score FROM s{later} s JOIN cross_raw c USING (npi)"""
    )
    con.unregister("cross_raw")
    midrank(con, "cross_s", ["ml_score", "cross_score"])
    rank_corr, = con.execute("SELECT corr(ml_score_pct, cross_score_pct) FROM cross_s").fetchall()[0]
    own1, cross1, both1 = con.execute(
        """SELECT count(*) FILTER (WHERE ml_score_pct >= 0.99), count(*) FILTER (WHERE cross_score_pct >= 0.99),
                  count(*) FILTER (WHERE ml_score_pct >= 0.99 AND cross_score_pct >= 0.99) FROM cross_s"""
    ).fetchall()[0]
    out = {"rank_corr": rank_corr, "own1": own1, "cross1": cross1, "both1": both1}
    # Repeat outliers: the earlier year's top 1%, if assessed in the later year.
    later_cols = {"model": "c.cross_score_pct", "baseline": "l.baseline_score_pct",
                  "model (own)": "l.ml_score_pct"}
    for name, col in later_cols.items():
        early = "ml_score_pct" if name.startswith("model") else "baseline_score_pct"
        top, assessed, r1, r5 = con.execute(
            f"""SELECT count(*), count(l.npi),
                       count(*) FILTER (WHERE {col} >= 0.99), count(*) FILTER (WHERE {col} >= 0.95)
                FROM s{earlier} e LEFT JOIN s{later} l USING (npi) LEFT JOIN cross_s c USING (npi)
                WHERE e.{early} >= 0.99"""
        ).fetchall()[0]
        out[name] = {"top": top, "assessed": assessed, "r1": r1, "r5": r5}
    return out


# ── 4. Model vs baseline ─────────────────────────────────────────────────────


def split_top1(con: duckdb.DuckDBPyConnection, year: int, earlier: int) -> list[tuple]:
    """(part, providers, later LEIE exclusions (recorded), in the earlier year's top 1% by the same method)."""
    return con.execute(
        f"""WITH t AS (
              SELECT s.npi,
                     CASE WHEN s.ml_score_pct >= 0.99 AND s.baseline_score_pct >= 0.99 THEN 'both'
                          WHEN s.ml_score_pct >= 0.99 THEN 'model only'
                          WHEN s.baseline_score_pct >= 0.99 THEN 'baseline only' END AS part,
                     coalesce(l.recorded AND l.excluded > DATE '{year}-12-31', false) AS later_excl,
                     l.npi IS NOT NULL AND l.excluded <= DATE '{year}-12-31' AS already,
                     e.ml_score_pct >= 0.99 AS e_model, e.baseline_score_pct >= 0.99 AS e_base
              FROM s{year} s LEFT JOIN leie l USING (npi) LEFT JOIN s{earlier} e USING (npi))
            SELECT part, count(*),
                   count(*) FILTER (WHERE later_excl),
                   count(*) FILTER (WHERE CASE part WHEN 'baseline only' THEN e_base
                                                    WHEN 'model only' THEN e_model
                                                    ELSE e_model OR e_base END)
            FROM t WHERE part IS NOT NULL AND NOT already
            GROUP BY part ORDER BY CASE part WHEN 'both' THEN 1 WHEN 'model only' THEN 2 ELSE 3 END"""
    ).fetchall()


# ── 1. Top 25 ────────────────────────────────────────────────────────────────


def peer_medians(con: duckdb.DuckDBPyConnection, year: int) -> None:
    """Table med: (npi, feature, peer median) for the year's assessed providers, using the same
    peers as the scores (specialty in state, or specialty nationwide for a US group)."""
    parts = [
        f"SELECT npi, specialty, state, peer_group LIKE '% US' AS national, '{f}' AS feature, "
        f"{f}::DOUBLE AS v FROM f{year} WHERE not_assessed IS NULL AND {f} IS NOT NULL"
        for f in FEATURES
    ]
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE med AS
            WITH long AS ({' UNION ALL '.join(parts)}),
            st AS (SELECT specialty, state, feature, median(v) AS m FROM long GROUP BY ALL),
            us AS (SELECT specialty, feature, median(v) AS m FROM long GROUP BY ALL)
            SELECT l.npi, l.feature, l.v, CASE WHEN l.national THEN us.m ELSE st.m END AS peer_median
            FROM long l JOIN st USING (specialty, state, feature) JOIN us USING (specialty, feature)"""
    )


def top_providers(con: duckdb.DuckDBPyConnection, year: int, earlier: int) -> list[dict]:
    peer_medians(con, year)
    rows = con.execute(
        f"""SELECT a.npi, f.peer_group, f.entity_type, f.paid, f.patients, s.ml_score, s.baseline_score_pct,
                   e.ml_score_pct AS earlier_pct, a.reasons, l.excluded, l.type, l.recorded
            FROM a{year} a JOIN f{year} f USING (npi) JOIN s{year} s USING (npi)
            LEFT JOIN s{earlier} e USING (npi) LEFT JOIN leie l USING (npi)
            ORDER BY a.ml_score DESC, a.npi LIMIT {TOP_N}"""
    ).fetchall()
    keys = ["npi", "peer_group", "entity_type", "paid", "patients", "ml_score", "baseline_pct",
            "earlier_pct", "reasons", "leie_date", "leie_type", "leie_recorded"]
    out = [dict(zip(keys, r)) for r in rows]
    for p in out:
        meds = dict(con.execute(
            "SELECT feature, struct_pack(v, peer_median) FROM med WHERE npi = ?", [p["npi"]]
        ).fetchall())
        p["details"] = [(r["feature"], r["z"], meds.get(r["feature"])) for r in p["reasons"]]
    return out


# ── Report ───────────────────────────────────────────────────────────────────


def fmt_value(feature: str, v: float | None) -> str:
    if v is None:
        return "–"
    if feature.endswith("_share"):
        return f"{100 * v:.0f}%"
    if feature in ("paid_vs_peers", "max_code_price_ratio", "lines_vs_peers"):
        return f"{v:.1f}×"
    if feature == "tenure_years":
        return f"{v:.1f} y"
    if feature in ("patients", "distinct_codes"):
        return f"{v:,.0f}"
    return f"{v:.1f}"


def money(x: float) -> str:
    return f"${x / 1e6:,.1f} m" if x >= 1e6 else f"${x / 1e3:,.0f} k"


def leie_table(title: str, checks: list[tuple[str, dict]]) -> list[str]:
    out = [f"### {title}", "",
           "| Group | Providers excluded later | Score | AUC (95% range) | In top 1% (chance) | In top 5% (chance) |",
           "|---|---:|---|---|---:|---:|"]
    for label, c in checks:
        for name in SCORES:
            s = c[name]
            auc = "–" if c["pos"] == 0 else f"{s['auc']:.2f} ({s['lo']:.2f}–{s['hi']:.2f})"
            out.append(f"| {label} | {c['pos']:,} | {name} | {auc} | {s['top1']} ({s['exp1']:.1f}) | "
                       f"{s['top5']} ({s['exp5']:.1f}) |")
    return out + [""]


def render(year: int, earlier: int, top: list[dict], names: dict, leie: dict, stab: dict,
           split: list[tuple]) -> str:
    out = [
        f"# BillingPatternAnomalyModel evaluation, {year} (step 4)",
        "",
        f"Run {date.today().isoformat()}. **Names real providers: keep it on this machine, out of git, "
        "and do not share it.** A high score is an *unusual billing pattern* worth a look, never a "
        "finding of wrongdoing; some of these providers will be legitimate.",
        "",
        "Scores are compared as mid-rank percentiles (0 to 1). `model` is the Isolation Forest, "
        "`baseline` the percentile baseline.",
        "",
        f"## 1. The model's top {TOP_N}, {year}",
        "",
        "Reasons: the feature, the provider's value, the peer median, and how many peer spreads apart. "
        f"Baseline: its percentile under the baseline. {earlier}: its model percentile that year. "
        "Peer groups read \"<NPPES taxonomy> <person or org> <state or US>\".",
        "",
        f"| # | Provider | Peer group | Paid | Patients | Reasons | Baseline | {earlier} | LEIE |",
        "|---:|---|---|---:|---:|---|---:|---:|---|",
    ]
    for i, p in enumerate(top, 1):
        name, cred, etype = names.get(p["npi"], ("(not in NPPES)", None, p["entity_type"]))
        who = f"{name}{', ' + cred if cred else ''} ({'person' if etype == 1 else 'organisation'}) {p['npi']}"
        reasons = "; ".join(
            f"{f} {fmt_value(f, m['v'] if m else None)} vs {fmt_value(f, m['peer_median'] if m else None)} "
            f"({z:.1f})"
            for f, z, m in p["details"]
        ) or "none 3+ spreads out (a combination)"
        early = "–" if p["earlier_pct"] is None else f"{p['earlier_pct']:.3f}"
        on_leie = "–" if p["leie_date"] is None else (
            f"{p['leie_type']} {p['leie_date']}" + ("" if p["leie_recorded"] else " (name match)"))
        out.append(f"| {i} | {who} | {p['peer_group']} | {money(p['paid'])} | {p['patients']:,.0f} | "
                   f"{reasons} | {p['baseline_pct']:.3f} | {early} | {on_leie} |")

    out += [
        "",
        "## 2. LEIE check: do providers excluded later rank high?",
        "",
        "Neither score ever saw the LEIE. AUC is the chance that a provider excluded after the year "
        "outranks one never excluded: 0.5 is chance, 1.0 perfect. *Chance* is how many would land "
        "there at random. Exclusions arrive years late and many are not about billing, so a modest "
        "AUC is expected.",
        "",
    ]
    for y in (year, earlier):
        out += leie_table(f"Scored on {y}, excluded after {y}", leie[y])

    s = stab
    out += [
        f"## 3. Stability: {earlier}'s model on {year}",
        "",
        f"- {earlier}'s model scoring {year}'s providers against {year}'s own model: rank correlation "
        f"{s['rank_corr']:.3f}; top 1% {s['both1']:,} of {s['own1']:,} the same ({pct(s['both1'], s['own1'])}).",
        "",
        f"Repeat outliers: of {earlier}'s top 1%, how many are in {year}'s top 1% and 5% again "
        f"({year} scored by {earlier}'s model for `model`, by {year}'s own for `model (own)`):",
        "",
        f"| Score | {earlier} top 1% | Assessed in {year} | Top 1% again | Top 5% again |",
        "|---|---:|---:|---:|---:|",
    ]
    for name in ("model", "model (own)", "baseline"):
        r = s[name]
        out.append(f"| {name} | {r['top']:,} | {r['assessed']:,} | {r['r1']:,} ({pct(r['r1'], r['assessed'])}) | "
                   f"{r['r5']:,} ({pct(r['r5'], r['assessed'])}) |")

    out += [
        "",
        f"## 4. Model vs baseline: {year}'s top 1% in three parts",
        "",
        f"*Excluded later*: recorded-NPI providers excluded after {year} (providers already excluded "
        f"are left out). *Repeat*: also in {earlier}'s top 1% by the same method (either, for *both*).",
        "",
        "| Part | Providers | Excluded later | Rate | Repeat |",
        "|---|---:|---:|---:|---:|",
    ]
    for part, n, excl, rep in split:
        out.append(f"| {part} | {n:,} | {excl} | {pct(excl, n)} | {rep:,} ({pct(rep, n)}) |")
    out += [""]
    return "\n".join(out)


def summary(year: int, earlier: int, top: list[dict], leie: dict, stab: dict, split: list[tuple]) -> dict:
    """The report's numbers, without any provider: for ml_model_versions.results."""
    def clean(x):
        if isinstance(x, float):
            return None if math.isnan(x) else round(x, 4)
        if isinstance(x, dict):
            return {k: clean(v) for k, v in x.items()}
        if isinstance(x, (list, tuple)):
            return [clean(v) for v in x]
        return x

    return clean({
        "year": year,
        "earlier_year": earlier,
        "top_n": {"providers": len(top),
                  "organisations": sum(1 for p in top if p["entity_type"] == 2),
                  "on_leie": sum(1 for p in top if p["leie_date"] is not None)},
        "leie": {str(y): {label: c for label, c in checks} for y, checks in leie.items()},
        "stability": stab,
        "top1_split": {part: {"providers": n, "excluded_later": e, "repeat": r} for part, n, e, r in split},
    })


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description="Evaluate BillingPatternAnomalyModel (Phase 2, step 4)")
    parser.add_argument("--year", type=int, default=2023)
    parser.add_argument("--earlier", type=int, default=None, help="default: the year before")
    args = parser.parse_args(argv)
    earlier = args.earlier or args.year - 1
    for y in (earlier, args.year):
        for name, cmd in [("billing", "features"), ("baseline", "baseline"), ("anomaly", "anomaly")]:
            if not (FEATURES_DIR / f"{name}-{y}.parquet").exists():
                raise SystemExit(f"{name}-{y}.parquet not found. Build it: uv run claims-ml-{cmd} --year {y}")
    if not (ba.ARTIFACTS_DIR / f"billing-anomaly-{earlier}.joblib").exists():
        raise SystemExit(f"No {earlier} model. Train it: uv run claims-ml-anomaly --year {earlier}")

    con = duckdb.connect()
    rng = np.random.default_rng(SEED)
    print(f"Evaluating {args.year} (earlier year {earlier}) ...", flush=True)
    for y in (earlier, args.year):
        load_year(con, y)
    with db.connect() as pg:
        load_leie(con, leie_rows(pg))
        top = top_providers(con, args.year, earlier)
        names = nppes_names(pg, [p["npi"] for p in top])
    leie = {
        y: [("Recorded NPI, all types", leie_check(con, y, rng)),
            ("Recorded NPI, billing-related", leie_check(con, y, rng, billing_only=True)),
            ("Recorded NPI, other reasons", leie_check(con, y, rng, billing_only=False)),
            ("Name match only", leie_check(con, y, rng, recorded=False))]
        for y in (args.year, earlier)
    }
    stab = stability(con, earlier, args.year)
    split = split_top1(con, args.year, earlier)

    report = render(args.year, earlier, top, names, leie, stab, split)
    REPORTS_DIR.mkdir(parents=True, exist_ok=True)
    path = REPORTS_DIR / f"evaluation-{args.year}.md"
    path.write_text(report)
    numbers = REPORTS_DIR / f"evaluation-{args.year}.json"
    numbers.write_text(json.dumps(summary(args.year, earlier, top, leie, stab, split), indent=2) + "\n")
    print(f"Report: {path}  (names real providers: local only)")
    print(f"Numbers: {numbers}  (no provider named)")


if __name__ == "__main__":
    main()
