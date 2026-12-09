"""Billing-pattern features: one row per billing provider per year.

ML Phase 2, step 1 (docs/ML_PLAN.md): the inputs to BillingPatternAnomalyModel.

A provider is a billing NPI in the HHS spending data. Its specialty is its
NPPES taxonomy plus whether it is a person or an organisation ("207Q00000X
person"): a children's hospital and individual paediatricians share a
taxonomy but not a billing pattern, and when they were mixed (until
2026-12-07) all 25 top-ranked providers were organisations. Its peer group is
its specialty in its NPPES state, labelled "<specialty> <state>"; when that
group has fewer than MIN_PEERS assessed providers, every assessed provider
with the specialty nationwide, labelled "<specialty> US" (so a US group also
holds providers whose own group is a state one); when that is too small too,
the provider is not assessed. Every provider in the year's data gets a
row, assessed or not, and a not-assessed row says why.

Features (all for one calendar year):

- patients            sum of TOTAL_PATIENTS. The data counts patients per
                      procedure code per month, so one patient seen in two
                      months or for two codes counts twice.
- lines_vs_peers      claim lines / the lines its patients would have at the
                      state's median lines per patient for each of its codes
                      (1.0 = typical; since 2026-12-08, ML_PLAN fix 4 step B),
                      counting every assessed provider that bills the code in
                      the state, whatever its specialty. Codes with fewer than
                      MIN_CODE_PEERS billers in the state are left out of both
                      sides. 15-minute and daily codes have many lines per
                      patient for everyone, so they no longer look unusual.
- (not scored) lines_per_patient: claim lines / patients. Scored until
                      2026-12-08; kept in the file for reference.
- paid_vs_peers       money paid / what the median price per claim line in
                      the provider's state would have paid for the same codes
                      (1.0 = typical), counting every assessed provider that
                      bills the code there, whatever its specialty (since
                      2026-12-08; before, only its peer group). Only codes
                      that MIN_CODE_PEERS providers bill in the state, at a
                      median of at least MIN_PRICE a line: many codes are paid $0 or
                      cents (bundled add-ons, encounter records), and dividing
                      by those made normal prices look thousands of times high.
- max_code_price_ratio  the highest price ratio among the provider's priced
                      codes that bring in at least MAX_CODE_MIN_SHARE of its
                      money: the code's price per line / the state's median
                      for it (since 2026-12-08). paid_vs_peers averages over
                      all codes, so one code billed at 12x the state's price
                      next to normally priced ones read as 2x.
- peak_month_ratio    busiest month's money paid / median active month's;
                      empty with fewer than MIN_PEAK_MONTHS active months or
                      a median month paid under MIN_PEAK_MEDIAN_PAID (a month
                      of a few dollars made a normal month look thousands of
                      times "busier"). In money, not claim
                      lines, since 2026-12-08: codes billed in 15-minute units
                      made a month with a few hundred cheap lines look like a
                      surge. Too few months leaves no "typical" month to
                      compare with, as HHS drops a small provider's quiet
                      months (fewer than 12 patients).
- (not scored) top_level_visit_share: share of office visits (99202–99205,
                      99211–99215) billed at the highest level (99205, 99215);
                      empty with fewer than MIN_VISIT_LINES. Kept in the file
                      for reference, but not in FEATURES since 2026-12-07:
                      HHS leaves out rows with fewer than 12 patients, so
                      most providers show no top-level visits at all, the
                      peer median is 0, and a provider with a few showed as
                      "100% vs 0%".
- distinct_codes      number of procedure codes billed
- top_code_share      share of claim lines in the provider's top code
- tenure_years        years from NPPES enumeration to the end of the year

HHS leaves out every row with fewer than 12 patients, so small providers and
rare codes are under-counted. A provider paid under MIN_PAID in the year is not
assessed (since 2026-12-08): at a few thousand dollars, one odd code or month
made the provider look extreme, and there is little money to recover.

Usage:  uv run claims-ml-features [--year 2023] [--parquet PATH]
Writes data/features/billing-<year>.parquet (one row per NPI; stays out of git)
and data/reports/features-<year>.md (counts and distributions only).
"""

import argparse
from datetime import date
from pathlib import Path

import duckdb

from claims_ml.sources import db
from claims_ml.sources.coverage import HAS_BILLING, REPORTS_DIR, npi_valid, open_spending, pct, usd
from claims_ml.sources.download import DATA_DIR, TARGET

FEATURES_DIR = DATA_DIR / "features"

MIN_PEERS = 30          # assessed providers needed for a peer group
MIN_LINES = 100         # claim lines in the year to be assessed
MIN_PAID = 10_000       # dollars paid in the year to be assessed
MIN_MONTHS = 3          # months with billing in the year to be assessed
MIN_VISIT_LINES = 20    # office-visit lines needed for top_level_visit_share
MIN_PEAK_MONTHS = 6     # active months needed for peak_month_ratio
MIN_PEAK_MEDIAN_PAID = 1_000  # dollars in the median month needed for peak_month_ratio
MIN_CODE_PEERS = 5      # providers billing a code in the state for a median price
MAX_CODE_MIN_SHARE = 0.10  # share of the provider's money a code needs for max_code_price_ratio
MIN_PRICE = 1.0         # dollars a line: codes with a lower peer median are not priced

OFFICE_VISITS = ("99202", "99203", "99204", "99205", "99211", "99212", "99213", "99214", "99215")
TOP_LEVEL_VISITS = ("99205", "99215")

FEATURES = [
    "patients",
    "lines_vs_peers",
    "paid_vs_peers",
    "max_code_price_ratio",
    "peak_month_ratio",
    "distinct_codes",
    "top_code_share",
    "tenure_years",
]


def sql_list(values) -> str:
    return ", ".join(f"'{v}'" for v in values)


# ── From the spending data ───────────────────────────────────────────────────


def year_rows(con: duckdb.DuckDBPyConnection, year: int) -> None:
    """Table y: the year's rows that have a billing provider."""
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE y AS
            SELECT BILLING_PROVIDER_NPI_NUM AS npi, HCPCS_CODE AS code,
                   CLAIM_FROM_MONTH AS month, TOTAL_PATIENTS AS patients,
                   TOTAL_CLAIM_LINES AS lines, TOTAL_PAID AS paid
            FROM spending
            WHERE {HAS_BILLING} AND CLAIM_FROM_MONTH LIKE '{year}-%'"""
    )


def provider_volume(con: duckdb.DuckDBPyConnection) -> None:
    """Table v: per-provider volume and the features that need no peer group."""
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE v AS
            WITH by_month AS (
              SELECT npi, month, sum(paid) AS paid FROM y GROUP BY npi, month
            ),
            months AS (
              SELECT npi, count(*) AS months_active,
                     CASE WHEN count(*) >= {MIN_PEAK_MONTHS} AND median(paid) >= {MIN_PEAK_MEDIAN_PAID}
                          THEN max(paid) / median(paid) END AS peak_month_ratio
              FROM by_month GROUP BY npi
            ),
            by_code AS (
              SELECT npi, code, sum(lines) AS lines FROM y GROUP BY npi, code
            ),
            codes AS (
              SELECT npi, count(*) AS distinct_codes,
                     max(lines) / nullif(sum(lines), 0) AS top_code_share,
                     sum(lines) FILTER (WHERE code IN ({sql_list(OFFICE_VISITS)})) AS visit_lines,
                     sum(lines) FILTER (WHERE code IN ({sql_list(TOP_LEVEL_VISITS)})) AS top_visit_lines
              FROM by_code GROUP BY npi
            ),
            totals AS (
              SELECT npi, sum(patients) AS patients, sum(lines) AS lines, sum(paid) AS paid
              FROM y GROUP BY npi
            )
            SELECT t.npi, t.patients, t.lines, t.paid,
                   t.lines / nullif(t.patients, 0) AS lines_per_patient,
                   m.months_active, m.peak_month_ratio,
                   c.distinct_codes, c.top_code_share,
                   coalesce(c.visit_lines, 0) AS visit_lines,
                   CASE WHEN coalesce(c.visit_lines, 0) >= {MIN_VISIT_LINES}
                        THEN coalesce(c.top_visit_lines, 0) / c.visit_lines END AS top_level_visit_share
            FROM totals t JOIN months m USING (npi) JOIN codes c USING (npi)"""
    )


# ── From NPPES (Postgres) ────────────────────────────────────────────────────


def nppes_details(pg, npis: list[str]) -> list[tuple]:
    """(npi, entity_type, taxonomy, state, enumeration_date) for the NPIs found."""
    with pg.cursor() as cur:
        cur.execute("CREATE TEMP TABLE want (npi text PRIMARY KEY) ON COMMIT DROP")
        with cur.copy("COPY want FROM STDIN") as copy:
            for n in npis:
                copy.write_row((n,))
        cur.execute(
            """SELECT n.npi, n.entity_type, nullif(trim(n.taxonomy), ''),
                      nullif(trim(n.state), ''), n.enumeration_date
               FROM want w JOIN nppes_providers n ON n.npi = w.npi"""
        )
        rows = cur.fetchall()
        pg.rollback()
        return rows


def load_nppes(con: duckdb.DuckDBPyConnection, rows) -> None:
    con.execute(
        """CREATE OR REPLACE TEMP TABLE nppes
           (npi VARCHAR, entity_type INTEGER, taxonomy VARCHAR, state VARCHAR, enumeration_date DATE)"""
    )
    if rows:
        con.executemany("INSERT INTO nppes VALUES (?, ?, ?, ?, ?)", rows)


# ── Assessment and peer groups ───────────────────────────────────────────────


def assess(con: duckdb.DuckDBPyConnection, year: int, valid_npis: list[str]) -> None:
    """Table p: every provider with its not-assessed reason (NULL = assessed) and peer group."""
    con.execute("CREATE OR REPLACE TEMP TABLE valid (npi VARCHAR)")
    con.executemany("INSERT INTO valid VALUES (?)", [(n,) for n in valid_npis])
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE p0 AS
            SELECT v.*, n.entity_type, n.taxonomy, n.state,
                   n.taxonomy || CASE n.entity_type WHEN 1 THEN ' person' ELSE ' org' END AS specialty,
                   date_diff('day', n.enumeration_date, DATE '{year}-12-31') / 365.25 AS tenure_years,
                   CASE
                     WHEN v.npi NOT IN (SELECT npi FROM valid) THEN 'not a valid NPI'
                     WHEN n.npi IS NULL THEN 'not in NPPES'
                     WHEN n.taxonomy IS NULL THEN 'no specialty in NPPES'
                     WHEN v.paid <= 0 THEN 'nothing paid (net)'
                     WHEN v.lines < {MIN_LINES} THEN 'fewer than {MIN_LINES} claim lines'
                     WHEN v.paid < {MIN_PAID} THEN 'paid less than ${MIN_PAID:,}'
                     WHEN v.months_active < {MIN_MONTHS} THEN 'billed in fewer than {MIN_MONTHS} months'
                   END AS not_assessed
            FROM v LEFT JOIN nppes n USING (npi)"""
    )
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE p AS
            WITH sizes AS (
              SELECT npi,
                     count(*) FILTER (WHERE not_assessed IS NULL)
                       OVER (PARTITION BY specialty, state) AS state_peers,
                     count(*) FILTER (WHERE not_assessed IS NULL)
                       OVER (PARTITION BY specialty) AS national_peers
              FROM p0
            )
            SELECT p0.* REPLACE (
                     CASE WHEN p0.not_assessed IS NULL AND s.national_peers < {MIN_PEERS}
                          THEN 'fewer than {MIN_PEERS} peers' ELSE p0.not_assessed END AS not_assessed),
                   CASE WHEN p0.not_assessed IS NOT NULL OR s.national_peers < {MIN_PEERS} THEN NULL
                        WHEN p0.state IS NOT NULL AND s.state_peers >= {MIN_PEERS}
                          THEN p0.specialty || ' ' || p0.state
                        ELSE p0.specialty || ' US' END AS peer_group
            FROM p0 JOIN sizes s USING (npi)"""
    )


def paid_vs_peers(con: duckdb.DuckDBPyConnection) -> None:
    """Table pv: paid_vs_peers and max_code_price_ratio, per provider.

    paid_vs_peers is money paid / money at the state's median price per line.

    Since 2026-12-08 (ML_PLAN fix 4, step A) a code's price is compared with
    every assessed provider billing that code in the same state, whatever
    their specialty: state Medicaid programs set rates by code, and specialty
    peers missed providers billing outside their NPPES taxonomy. There is no
    nationwide fallback: a code with fewer than MIN_CODE_PEERS billers in the
    state (a territory, a rare code), or a median price under MIN_PRICE, is
    left out of both sides; a provider with no priced code has no value.
    """
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE pv AS
            WITH pc AS (
              SELECT p.npi, p.state, y.code, sum(y.lines) AS lines, sum(y.paid) AS paid
              FROM y JOIN p USING (npi)
              WHERE p.peer_group IS NOT NULL AND p.state IS NOT NULL
              GROUP BY ALL
            ),
            med AS (
              SELECT state, code, median(paid / lines) AS price
              FROM pc WHERE lines > 0 GROUP BY ALL HAVING count(*) >= {MIN_CODE_PEERS}
            ),
            total AS (SELECT npi, sum(paid) AS paid FROM pc GROUP BY npi),
            priced AS (
              SELECT pc.npi, pc.lines, pc.paid, med.price, total.paid AS total_paid
              FROM pc JOIN med USING (state, code) JOIN total USING (npi)
            )
            SELECT npi,
                   sum(paid) / nullif(sum(lines * price), 0) AS paid_vs_peers,
                   max(paid / (lines * price))
                     FILTER (WHERE lines > 0 AND paid >= {MAX_CODE_MIN_SHARE} * total_paid) AS max_code_price_ratio,
                   sum(lines) AS priced_lines
            FROM priced WHERE price >= {MIN_PRICE}
            GROUP BY npi"""
    )


def lines_vs_peers(con: duckdb.DuckDBPyConnection) -> None:
    """Table lv: claim lines / lines expected from the state's median lines per patient per code."""
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE lv AS
            WITH pc AS (
              SELECT p.npi, p.state, y.code, sum(y.lines) AS lines, sum(y.patients) AS patients
              FROM y JOIN p USING (npi)
              WHERE p.peer_group IS NOT NULL AND p.state IS NOT NULL
              GROUP BY ALL
            ),
            med AS (
              SELECT state, code, median(lines / patients) AS lpp
              FROM pc WHERE patients > 0 GROUP BY ALL HAVING count(*) >= {MIN_CODE_PEERS}
            )
            SELECT npi, sum(lines) / nullif(sum(patients * lpp), 0) AS lines_vs_peers
            FROM pc JOIN med USING (state, code)
            WHERE patients > 0
            GROUP BY npi"""
    )


def build(con: duckdb.DuckDBPyConnection, year: int, nppes_lookup) -> None:
    """Fill table features for the year (spending view must exist on con).

    nppes_lookup(npis) returns nppes_details rows; main passes the Postgres one.
    """
    year_rows(con, year)
    provider_volume(con)
    npis = [r[0] for r in con.execute("SELECT npi FROM v").fetchall()]
    valid = [n for n in npis if npi_valid(n)]
    load_nppes(con, nppes_lookup(valid))
    assess(con, year, valid)
    paid_vs_peers(con)
    lines_vs_peers(con)
    con.execute(
        f"""CREATE OR REPLACE TEMP TABLE features AS
            SELECT p.npi, {year} AS year, p.entity_type, p.taxonomy, p.specialty, p.state, p.peer_group,
                   p.not_assessed, p.lines, p.paid, p.months_active, p.visit_lines,
                   coalesce(pv.priced_lines, 0) AS priced_lines,
                   p.patients, lv.lines_vs_peers, p.lines_per_patient, pv.paid_vs_peers, pv.max_code_price_ratio, p.peak_month_ratio,
                   p.distinct_codes, p.top_code_share, p.tenure_years,
                   p.top_level_visit_share
            FROM p LEFT JOIN pv USING (npi) LEFT JOIN lv USING (npi)
            ORDER BY p.npi"""
    )


# ── Report ───────────────────────────────────────────────────────────────────


def render(con: duckdb.DuckDBPyConnection, year: int, out_path: Path) -> str:
    total, assessed, groups, state_groups = con.execute(
        """SELECT count(*), count(*) FILTER (WHERE not_assessed IS NULL),
                  count(DISTINCT peer_group),
                  count(DISTINCT peer_group) FILTER (WHERE peer_group NOT LIKE '% US')
           FROM features"""
    ).fetchone()
    paid_all, paid_assessed = con.execute(
        "SELECT sum(paid), sum(paid) FILTER (WHERE not_assessed IS NULL) FROM features"
    ).fetchone()
    reasons = con.execute(
        """SELECT not_assessed, count(*), sum(paid) FROM features
           WHERE not_assessed IS NOT NULL GROUP BY 1 ORDER BY 2 DESC"""
    ).fetchall()
    national = con.execute(
        "SELECT count(*) FROM features WHERE peer_group LIKE '% US'"
    ).fetchone()[0]
    group_sizes = con.execute(
        """WITH g AS (
             SELECT peer_group,
                    CASE WHEN peer_group LIKE '% US'
                         THEN (SELECT count(*) FROM features a
                               WHERE a.not_assessed IS NULL AND a.specialty = f.specialty)
                         ELSE count(*) END AS n
             FROM features f WHERE peer_group IS NOT NULL GROUP BY peer_group, specialty
           )
           SELECT min(n), median(n), max(n) FROM g"""
    ).fetchone()

    out = [
        f"# Billing-pattern features, {year}",
        "",
        f"Built {date.today().isoformat()} from the HHS spending data and `nppes_providers`. "
        f"Counts and distributions only; no provider is named. The per-provider file is "
        f"`{out_path.name}` (out of git).",
        "",
        "## Who is assessed",
        "",
        f"- {total:,} billing providers in {year}; **{assessed:,} assessed** "
        f"({pct(assessed, total)}; {pct(float(paid_assessed or 0), float(paid_all or 0))} of the money)",
        f"- {groups:,} peer groups (specialty = NPPES taxonomy, person or organisation): "
        f"{state_groups:,} specialty-and-state groups, the rest specialty "
        f"nationwide (used by {national:,} providers whose state group has fewer than {MIN_PEERS})",
        f"- Peer group size (a US group counts every assessed provider with the specialty): smallest {group_sizes[0]}, median {int(group_sizes[1] or 0)}, largest {group_sizes[2]:,}",
        "",
        "| Not assessed because | Providers | Money paid |",
        "|---|---:|---:|",
    ]
    out += [f"| {r} | {n:,} | {usd(float(p or 0))} |" for r, n, p in reasons]
    out += [
        "",
        "## Feature distributions (assessed providers)",
        "",
        "| Feature | Has a value | 1st pct | Median | 99th pct | Max |",
        "|---|---:|---:|---:|---:|---:|",
    ]
    for f in FEATURES:
        n, p1, p50, p99, mx = con.execute(
            f"""SELECT count({f}), quantile_cont({f}, 0.01), quantile_cont({f}, 0.5),
                       quantile_cont({f}, 0.99), max({f})
                FROM features WHERE not_assessed IS NULL"""
        ).fetchone()
        fmt = lambda x: "" if x is None else (f"{x:,.0f}" if abs(x) >= 100 else f"{x:.2f}")
        out.append(f"| {f} | {pct(n, assessed)} | {fmt(p1)} | {fmt(p50)} | {fmt(p99)} | {fmt(mx)} |")
    out += [
        "",
        "Notes:",
        "",
        "- `patients` counts a patient once per procedure code per month, so it overstates people.",
        "- `top_level_visit_share` is no longer scored (kept in the file): HHS leaves out rows with fewer "
        "than 12 patients, so most providers show no top-level visits at all.",
        "- `tenure_years` stops at about 18.6: NPPES began issuing NPIs in 2005.",
        f"- `paid_vs_peers` uses only codes that at least {MIN_CODE_PEERS} peers bill at a median of "
        f"at least ${MIN_PRICE:.0f} a line; 14% of provider-and-code pairs are paid $0.",
        "- HHS leaves out every row with fewer than 12 patients, so small providers and rare codes are under-counted.",
        "",
    ]
    return "\n".join(out)


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description="Build billing-pattern features for one year")
    parser.add_argument("--year", type=int, default=2023,
                        help="calendar year (default 2023: 2024 is preliminary)")
    parser.add_argument("--parquet", type=Path, default=TARGET)
    args = parser.parse_args(argv)
    if not args.parquet.exists():
        raise SystemExit(f"{args.parquet} not found. Download it first: uv run claims-ml-download --yes")

    con = open_spending(args.parquet)
    print(f"Building {args.year} features ...", flush=True)
    with db.connect() as pg:
        build(con, args.year, lambda npis: nppes_details(pg, npis))

    FEATURES_DIR.mkdir(parents=True, exist_ok=True)
    out_path = FEATURES_DIR / f"billing-{args.year}.parquet"
    con.execute(f"COPY features TO '{out_path}' (FORMAT parquet)")
    report = render(con, args.year, out_path)
    REPORTS_DIR.mkdir(parents=True, exist_ok=True)
    report_path = REPORTS_DIR / f"features-{args.year}.md"
    report_path.write_text(report)
    print()
    print(report)
    print(f"Features: {out_path}\nReport:   {report_path}")


if __name__ == "__main__":
    main()
