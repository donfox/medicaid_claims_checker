"""Coverage report: how well the HHS spending data and the LEIE join to NPPES.

ML Phase 1's last step (docs/ML_PLAN.md). Counts and money totals only: no
provider names or NPIs are written, so the report can be shared.

- Spending data: rows, months, money paid; provider IDs that are not valid
  NPIs; how many billing and servicing NPIs are in nppes_providers.
- LEIE (from leie_exclusions): entries with an NPI recorded or a name match,
  and how many of them appear in the spending data, before and after their
  exclusion date (before = usable as labels in Phase 5).

Usage:  uv run claims-ml-coverage [--parquet PATH]
Writes ml_service/data/reports/coverage-<date>.md and prints it.
"""

import argparse
from dataclasses import dataclass
from datetime import date
from pathlib import Path

import duckdb

from claims_ml.sources import db
from claims_ml.sources.download import DATA_DIR, TARGET

REPORTS_DIR = DATA_DIR / "reports"


def npi_valid(value: str | None) -> bool:
    """10 digits, starting 1 or 2, with a correct check digit (Luhn with prefix 80840)."""
    if value is None or len(value) != 10 or not value.isdigit() or value[0] not in "12":
        return False
    total = 24  # the digits of the 80840 prefix, already doubled where needed
    for i, ch in enumerate(reversed(value[:9])):
        d = int(ch)
        if i % 2 == 0:
            d *= 2
            if d > 9:
                d -= 9
        total += d
    return (10 - total % 10) % 10 == int(value[9])


# ── Spending data (DuckDB over the Parquet file) ─────────────────────────────


def open_spending(parquet: Path) -> duckdb.DuckDBPyConnection:
    con = duckdb.connect()
    con.execute(f"CREATE VIEW spending AS SELECT * FROM read_parquet('{parquet}')")
    return con


# Rows with no billing provider are left out of every money figure: the
# 2026-02-09 release has 7.8 million of them, including 62 claiming between
# $1 billion and $7.5 trillion each (about $20 trillion), clearly errors.
HAS_BILLING = "BILLING_PROVIDER_NPI_NUM IS NOT NULL AND trim(BILLING_PROVIDER_NPI_NUM) <> ''"


def spending_totals(con: duckdb.DuckDBPyConnection) -> dict:
    rows, first, last = con.execute(
        "SELECT count(*), min(CLAIM_FROM_MONTH), max(CLAIM_FROM_MONTH) FROM spending"
    ).fetchone()
    no_billing, no_billing_huge = con.execute(
        f"""SELECT count(*), count(*) FILTER (WHERE TOTAL_PAID >= 1e9)
            FROM spending WHERE NOT ({HAS_BILLING})"""
    ).fetchone()
    paid, lines, negative, negative_paid = con.execute(
        f"""SELECT sum(TOTAL_PAID), sum(TOTAL_CLAIM_LINES),
                   count(*) FILTER (WHERE TOTAL_PAID < 0),
                   coalesce(sum(TOTAL_PAID) FILTER (WHERE TOTAL_PAID < 0), 0)
            FROM spending WHERE {HAS_BILLING}"""
    ).fetchone()
    by_year = con.execute(
        f"""SELECT left(CLAIM_FROM_MONTH, 4) AS y, count(*), sum(TOTAL_PAID)
            FROM spending WHERE {HAS_BILLING} GROUP BY y ORDER BY y"""
    ).fetchall()
    return {
        "rows": rows, "first": first, "last": last,
        "no_billing": no_billing, "no_billing_huge": no_billing_huge,
        "paid": paid or 0, "lines": lines or 0,
        "negative": negative, "negative_paid": negative_paid,
        "by_year": by_year,
    }


def provider_ids(con: duckdb.DuckDBPyConnection) -> list[tuple[str, str, float, int]]:
    """One row per (role, provider ID): role, ID, money paid, claim lines.

    Only rows with a billing provider (see HAS_BILLING).
    """
    return con.execute(
        f"""SELECT 'billing', BILLING_PROVIDER_NPI_NUM, sum(TOTAL_PAID), sum(TOTAL_CLAIM_LINES)
              FROM spending WHERE {HAS_BILLING} GROUP BY 2
            UNION ALL
            SELECT 'servicing', SERVICING_PROVIDER_NPI_NUM, sum(TOTAL_PAID), sum(TOTAL_CLAIM_LINES)
              FROM spending WHERE {HAS_BILLING} GROUP BY 2"""
    ).fetchall()


@dataclass
class IdCounts:
    ids: int = 0
    paid: float = 0.0
    invalid_ids: int = 0
    invalid_paid: float = 0.0
    missing_ids: int = 0
    missing_paid: float = 0.0


def split_ids(rows) -> tuple[dict[str, IdCounts], list[tuple[str, str, float, int]]]:
    """Counts per role, and the rows whose ID is a valid NPI."""
    counts = {"billing": IdCounts(), "servicing": IdCounts()}
    valid = []
    for role, pid, paid, lines in rows:
        c = counts[role]
        paid = float(paid or 0)
        c.ids += 1
        c.paid += paid
        if pid is None or pid.strip() == "":
            c.missing_ids += 1
            c.missing_paid += paid
        elif not npi_valid(pid):
            c.invalid_ids += 1
            c.invalid_paid += paid
        else:
            valid.append((role, pid, paid, int(lines or 0)))
    return counts, valid


# ── Joins to nppes_providers (Postgres) ──────────────────────────────────────


def nppes_match(pg, valid_rows) -> dict[str, dict]:
    """For each role: valid NPIs, how many are in nppes_providers, and their status."""
    with pg.cursor() as cur:
        cur.execute(
            "CREATE TEMP TABLE spend_npi (role text, npi text, paid numeric, lines bigint) ON COMMIT DROP"
        )
        with cur.copy("COPY spend_npi FROM STDIN") as copy:
            for row in valid_rows:
                copy.write_row(row)
        cur.execute(
            """SELECT s.role,
                      count(*), sum(s.paid),
                      count(n.npi), coalesce(sum(s.paid) FILTER (WHERE n.npi IS NOT NULL), 0),
                      count(*) FILTER (WHERE n.entity_type = 1),
                      count(*) FILTER (WHERE n.entity_type = 2),
                      count(*) FILTER (WHERE n.deactivation_date IS NOT NULL
                                         AND (n.reactivation_date IS NULL
                                              OR n.reactivation_date < n.deactivation_date)),
                      count(*) FILTER (WHERE n.dropped_on IS NOT NULL)
               FROM spend_npi s LEFT JOIN nppes_providers n ON n.npi = s.npi
               GROUP BY s.role"""
        )
        out = {}
        for role, npis, paid, matched, matched_paid, ind, org, deact, dropped in cur.fetchall():
            out[role] = {
                "npis": npis,
                "paid": float(paid or 0),
                "matched": matched,
                "matched_paid": float(matched_paid),
                "individual": ind,
                "organization": org,
                "deactivated": deact,
                "dropped": dropped,
            }
        pg.rollback()
        return out


# ── LEIE ─────────────────────────────────────────────────────────────────────


def leie_counts(pg) -> dict:
    with pg.cursor() as cur:
        cur.execute(
            """SELECT count(*),
                      count(npi),
                      count(DISTINCT npi),
                      count(DISTINCT l.npi) FILTER (WHERE EXISTS
                          (SELECT 1 FROM nppes_providers n WHERE n.npi = l.npi)),
                      count(*) FILTER (WHERE npi IS NULL AND matched_npi IS NOT NULL),
                      count(*) FILTER (WHERE npi IS NULL AND matched_npi IS NULL),
                      count(*) FILTER (WHERE exclusion_date BETWEEN '2018-01-01' AND '2024-12-31'),
                      count(*) FILTER (WHERE removed_on IS NULL)
               FROM leie_exclusions l"""
        )
        keys = ["rows", "with_npi", "distinct_npi", "npi_in_nppes", "name_matched",
                "no_npi_no_match", "excluded_2018_2024", "currently_listed"]
        return dict(zip(keys, cur.fetchone()))


def leie_providers(pg) -> list[tuple[str, str, date]]:
    """(NPI, how it was found, exclusion date) for entries with an NPI or a name match."""
    with pg.cursor() as cur:
        cur.execute(
            """SELECT coalesce(npi, matched_npi),
                      CASE WHEN npi IS NOT NULL THEN 'recorded' ELSE 'name_match' END,
                      exclusion_date
               FROM leie_exclusions
               WHERE npi IS NOT NULL OR matched_npi IS NOT NULL"""
        )
        return cur.fetchall()


def leie_in_spending(con: duckdb.DuckDBPyConnection, leie_rows) -> dict[str, dict]:
    """How many LEIE providers bill in the spending data, before and after exclusion.

    A provider with several LEIE entries is counted once, at its earliest
    exclusion date. Paid after the exclusion date is not a finding: entries
    can be reinstated, waived, or excluded for reasons other than fraud.
    """
    con.execute("CREATE OR REPLACE TEMP TABLE leie (npi VARCHAR, source VARCHAR, excluded DATE)")
    con.executemany("INSERT INTO leie VALUES (?, ?, ?)", leie_rows)
    rows = con.execute(
        """WITH l AS (
             SELECT npi, min(source) AS source, min(excluded) AS excluded FROM leie GROUP BY npi
           ),
           b AS (
             SELECT BILLING_PROVIDER_NPI_NUM AS npi,
                    strptime(CLAIM_FROM_MONTH || '-01', '%Y-%m-%d')::DATE AS month,
                    TOTAL_PAID AS paid
             FROM spending WHERE BILLING_PROVIDER_NPI_NUM IN (SELECT npi FROM l)
           ),
           per AS (
             SELECT l.npi, l.source,
                    count(b.npi) > 0 AS bills,
                    coalesce(sum(b.paid) FILTER (WHERE b.month < date_trunc('month', l.excluded)), 0) AS paid_before,
                    coalesce(sum(b.paid) FILTER (WHERE b.month > date_trunc('month', l.excluded)), 0) AS paid_after,
                    l.excluded BETWEEN DATE '2018-01-01' AND DATE '2024-12-31' AS excluded_in_window
             FROM l LEFT JOIN b ON b.npi = l.npi
             GROUP BY l.npi, l.source, l.excluded
           )
           SELECT source,
                  count(*),
                  count(*) FILTER (WHERE bills),
                  count(*) FILTER (WHERE paid_before > 0),
                  count(*) FILTER (WHERE paid_before > 0 AND excluded_in_window),
                  sum(paid_before),
                  count(*) FILTER (WHERE paid_after > 0),
                  sum(paid_after)
           FROM per GROUP BY source ORDER BY source DESC"""
    ).fetchall()
    keys = ["providers", "bill", "billed_before", "billed_before_in_window",
            "paid_before", "billed_after", "paid_after"]
    return {r[0]: dict(zip(keys, r[1:])) for r in rows}


# ── Report ───────────────────────────────────────────────────────────────────


def pct(part: float, whole: float) -> str:
    return f"{100 * part / whole:.1f}%" if whole else "n/a"


def usd(x: float) -> str:
    return f"${x / 1e9:,.2f} bn" if abs(x) >= 1e9 else f"${x / 1e6:,.1f} m"


def render(totals, id_counts, nppes, leie, leie_spend, parquet: Path) -> str:
    out = [
        f"# Coverage report, {date.today().isoformat()}",
        "",
        f"Spending data: `{parquet.name}`. Counts and totals only; no provider is named.",
        "",
        "## HHS Medicaid Provider Spending",
        "",
        f"- {totals['rows']:,} rows, months {totals['first']} to {totals['last']}",
        f"- **{totals['no_billing']:,} rows ({pct(totals['no_billing'], totals['rows'])}) have no billing "
        f"provider** and are left out of every money figure below. {totals['no_billing_huge']:,} of them "
        "claim $1 billion or more each, clearly errors in the published file.",
        f"- The rest: {usd(float(totals['paid']))} paid, {int(totals['lines']):,} claim lines",
        f"- {totals['negative']:,} rows have a negative amount ({usd(float(totals['negative_paid']))} in all), "
        "probably adjustments",
        "",
        "| Year | Rows | Paid |",
        "|---|---:|---:|",
    ]
    out += [f"| {y} | {n:,} | {usd(float(p))} |" for y, n, p in totals["by_year"]]
    out += [
        "",
        "## Provider IDs and NPPES",
        "",
        "Rows with a billing provider only. Share of money is of the money paid in those rows.",
        "",
        "| | Billing | Servicing |",
        "|---|---:|---:|",
    ]
    b, s = id_counts["billing"], id_counts["servicing"]
    nb, ns = nppes.get("billing", {}), nppes.get("servicing", {})

    def row(label, fb, fs):
        out.append(f"| {label} | {fb} | {fs} |")

    row("Distinct IDs", f"{b.ids:,}", f"{s.ids:,}")
    row("No servicing provider", "", f"{pct(s.missing_paid, s.paid)} of money")
    row("Not a valid NPI", f"{b.invalid_ids:,} ({pct(b.invalid_paid, b.paid)} of money)",
        f"{s.invalid_ids:,} ({pct(s.invalid_paid, s.paid)} of money)")
    row("Valid NPIs", f"{nb.get('npis', 0):,}", f"{ns.get('npis', 0):,}")
    row("… in nppes_providers",
        f"{nb.get('matched', 0):,} ({pct(nb.get('matched', 0), nb.get('npis', 0))}; {pct(nb.get('matched_paid', 0), b.paid)} of money)",
        f"{ns.get('matched', 0):,} ({pct(ns.get('matched', 0), ns.get('npis', 0))}; {pct(ns.get('matched_paid', 0), s.paid)} of money)")
    row("… of which individuals", f"{nb.get('individual', 0):,}", f"{ns.get('individual', 0):,}")
    row("… of which organizations", f"{nb.get('organization', 0):,}", f"{ns.get('organization', 0):,}")
    row("… deactivated in NPPES now", f"{nb.get('deactivated', 0):,}", f"{ns.get('deactivated', 0):,}")
    row("… dropped from the NPPES file", f"{nb.get('dropped', 0):,}", f"{ns.get('dropped', 0):,}")

    out += [
        "",
        "## LEIE (leie_exclusions)",
        "",
        f"- {leie['rows']:,} entries; {leie['currently_listed']:,} on the current list",
        f"- NPI recorded: {leie['with_npi']:,} ({pct(leie['with_npi'], leie['rows'])}), "
        f"{leie['distinct_npi']:,} distinct, {leie['npi_in_nppes']:,} of them in nppes_providers",
        f"- No NPI but a unique name-and-state match in NPPES: {leie['name_matched']:,}",
        f"- Neither: {leie['no_npi_no_match']:,} (unusable for joining)",
        f"- Excluded between 2018 and 2024, the spending data's years: {leie['excluded_2018_2024']:,}",
        "",
        "### LEIE providers in the spending data (as billing provider)",
        "",
        "A provider with several entries counts once, at its earliest exclusion. "
        "*Before* = paid in months before the exclusion month: the cases usable as "
        "labels in Phase 5. Money paid *after* the exclusion month is not a finding: "
        "entries can be reinstated or waived, and the data can lag.",
        "",
        "| | NPI recorded | Name match |",
        "|---|---:|---:|",
    ]
    r, m = leie_spend.get("recorded", {}), leie_spend.get("name_match", {})
    for label, key, money in [
        ("Providers", "providers", False),
        ("Bill in the data at all", "bill", False),
        ("Paid before exclusion", "billed_before", False),
        ("… and excluded 2018–2024", "billed_before_in_window", False),
        ("Money paid before exclusion", "paid_before", True),
        ("Paid after exclusion month", "billed_after", False),
        ("Money paid after exclusion month", "paid_after", True),
    ]:
        fmt = (lambda v: usd(float(v or 0))) if money else (lambda v: f"{v or 0:,}")
        row(label, fmt(r.get(key)), fmt(m.get(key)))

    out += [
        "",
        "Name matches are about 97% right where an NPI is also recorded, and "
        "less certain for entries without one.",
        "",
    ]
    return "\n".join(out)


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description="Coverage of the spending data and LEIE against NPPES")
    parser.add_argument("--parquet", type=Path, default=TARGET)
    args = parser.parse_args(argv)
    if not args.parquet.exists():
        raise SystemExit(f"{args.parquet} not found. Download it first: uv run claims-ml-download --yes")

    con = open_spending(args.parquet)
    print("Reading the spending data ...", flush=True)
    totals = spending_totals(con)
    id_counts, valid = split_ids(provider_ids(con))

    with db.connect() as pg:
        print("Joining to nppes_providers ...", flush=True)
        nppes = nppes_match(pg, valid)
        leie = leie_counts(pg)
        leie_rows = leie_providers(pg)

    print("Finding LEIE providers in the spending data ...", flush=True)
    leie_spend = leie_in_spending(con, leie_rows)

    report = render(totals, id_counts, nppes, leie, leie_spend, args.parquet)
    REPORTS_DIR.mkdir(parents=True, exist_ok=True)
    path = REPORTS_DIR / f"coverage-{date.today().isoformat()}.md"
    path.write_text(report)
    print()
    print(report)
    print(f"Written to {path}")


if __name__ == "__main__":
    main()
