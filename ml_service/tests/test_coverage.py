from datetime import date

import duckdb
import psycopg
import pytest

from claims_ml.sources import coverage


def with_check_digit(base9: str) -> str:
    """Append the NPI check digit to a 9-digit base, for building test NPIs."""
    for d in "0123456789":
        if coverage.npi_valid(base9 + d):
            return base9 + d
    raise AssertionError("no check digit found")


A = with_check_digit("123456789")  # the CMS example NPI, 1234567893
B = with_check_digit("198765432")
C = with_check_digit("100000001")


def test_npi_valid():
    assert A == "1234567893"
    assert coverage.npi_valid(A)
    assert not coverage.npi_valid("1234567890")  # wrong check digit
    assert not coverage.npi_valid("0000000000")
    assert not coverage.npi_valid("M961997600")
    assert not coverage.npi_valid("323456789")
    assert not coverage.npi_valid(None)


@pytest.fixture
def spending(tmp_path):
    path = tmp_path / "spending.parquet"
    con = duckdb.connect()
    con.execute(
        """CREATE TABLE t (BILLING_PROVIDER_NPI_NUM VARCHAR, SERVICING_PROVIDER_NPI_NUM VARCHAR,
                          HCPCS_CODE VARCHAR, CLAIM_FROM_MONTH VARCHAR, TOTAL_PATIENTS BIGINT,
                          TOTAL_CLAIM_LINES BIGINT, TOTAL_PAID DOUBLE)"""
    )
    con.executemany(
        "INSERT INTO t VALUES (?, ?, ?, ?, ?, ?, ?)",
        [
            (A, A, "99213", "2019-01", 20, 30, 1000.0),
            (A, B, "99214", "2020-06", 15, 15, 500.0),
            (B, None, "99213", "2020-07", 12, 12, 200.0),
            ("M961997600", "0000000000", "T1019", "2024-12", 11, 40, 300.0),
            (None, A, "20", "2018-06", 915, 8403, 7469333333258.64),  # error row: no billing
            (B, B, "99213", "2021-03", 11, 11, -50.0),                   # adjustment
        ],
    )
    con.execute(f"COPY t TO '{path}' (FORMAT parquet)")
    return path


def test_spending_totals_and_ids(spending):
    con = coverage.open_spending(spending)
    totals = coverage.spending_totals(con)
    assert totals["rows"] == 6
    assert (totals["first"], totals["last"]) == ("2018-06", "2024-12")
    assert totals["no_billing"] == 1 and totals["no_billing_huge"] == 1
    assert totals["paid"] == 1950.0  # the error row is left out
    assert totals["negative"] == 1 and totals["negative_paid"] == -50.0
    assert [y for y, _, _ in totals["by_year"]] == ["2019", "2020", "2021", "2024"]

    counts, valid = coverage.split_ids(coverage.provider_ids(con))
    assert counts["billing"].ids == 3
    assert counts["billing"].missing_ids == 0
    assert counts["billing"].invalid_ids == 1
    assert counts["billing"].invalid_paid == 300.0
    assert counts["servicing"].missing_ids == 1
    assert counts["servicing"].invalid_ids == 1
    assert sorted((r, n) for r, n, _, _ in valid) == [  # A as servicing only from billed rows
        ("billing", A), ("billing", B), ("servicing", A), ("servicing", B)
    ]


def test_leie_in_spending_before_and_after(spending):
    con = coverage.open_spending(spending)
    leie = [
        (A, "recorded", date(2020, 3, 15)),  # paid 2019-01 before, 2020-06 after
        (A, "recorded", date(2022, 1, 1)),   # same provider again: earliest date counts
        (B, "name_match", date(2019, 5, 1)), # paid only after
        (C, "recorded", date(2021, 1, 1)),   # not in the data
    ]
    got = coverage.leie_in_spending(con, leie)
    r, m = got["recorded"], got["name_match"]
    assert r["providers"] == 2 and r["bill"] == 1
    assert r["billed_before"] == 1 and r["billed_before_in_window"] == 1
    assert r["paid_before"] == 1000.0
    assert r["billed_after"] == 1 and r["paid_after"] == 500.0
    assert m["providers"] == 1 and m["billed_before"] == 0 and m["billed_after"] == 1


TEST_DB = "postgresql://postgres:postgres@localhost/medicaid_claims_checker_test"


@pytest.fixture
def pg():
    try:
        conn = psycopg.connect(TEST_DB)
    except psycopg.OperationalError:
        pytest.skip("test database not reachable")
    yield conn
    conn.rollback()
    conn.close()


def test_nppes_match_against_test_db(pg):
    with pg.cursor() as cur:
        cur.execute("DELETE FROM nppes_providers WHERE npi IN (%s, %s)", (A, B))
        cur.execute(
            """INSERT INTO nppes_providers
                 (npi, entity_type, provider_name, deactivation_date, inserted_at, updated_at)
               VALUES (%s, 1, 'Test Person', NULL, now(), now()),
                      (%s, 2, 'Test Org', '2023-01-01', now(), now())""",
            (A, B),
        )
    rows = [("billing", A, 100.0, 1), ("billing", B, 50.0, 1), ("billing", C, 25.0, 1)]
    got = coverage.nppes_match(pg, rows)["billing"]
    assert got["npis"] == 3
    assert got["matched"] == 2 and got["matched_paid"] == 150.0
    assert got["individual"] == 1 and got["organization"] == 1
    assert got["deactivated"] == 1
    # nppes_match rolls back, so the inserted rows are gone.
    with pg.cursor() as cur:
        cur.execute("SELECT count(*) FROM nppes_providers WHERE npi IN (%s, %s)", (A, B))
        assert cur.fetchone()[0] == 0


def test_render_names_no_provider(spending):
    con = coverage.open_spending(spending)
    totals = coverage.spending_totals(con)
    counts, _ = coverage.split_ids(coverage.provider_ids(con))
    leie = dict.fromkeys(
        ["rows", "with_npi", "distinct_npi", "npi_in_nppes", "name_matched",
         "no_npi_no_match", "excluded_2018_2024", "currently_listed"], 1
    )
    text = coverage.render(totals, counts, {}, leie, {}, spending)
    assert "Coverage report" in text
    assert A not in text and B not in text
