from datetime import date

import duckdb
import pytest

from claims_ml.sources import coverage
from claims_ml.features import billing


def with_check_digit(base9: str) -> str:
    return next(base9 + d for d in "0123456789" if coverage.npi_valid(base9 + d))


# Seven valid NPIs, plus one that is not an NPI.
F1, F2, F3, G1, U1, NOT_IN_NPPES, SMALL, ORG, W1, W2, W3 = (
    with_check_digit(f"1{i:08d}") for i in range(1, 12)
)

NPPES = {
    F1: (1, "T", "FL", date(2013, 12, 31)),
    F2: (1, "T", "FL", date(2020, 1, 1)),
    F3: (1, "T", "FL", date(2020, 1, 1)),
    G1: (1, "T", "GA", date(2020, 1, 1)),  # alone in GA: falls back to "T person US"
    U1: (1, "U", "FL", date(2020, 1, 1)),  # only provider with taxonomy U
    SMALL: (1, "T", "FL", date(2020, 1, 1)),
    ORG: (2, "T", "FL", date(2020, 1, 1)),  # same taxonomy, an organisation: not F1's peer
    W1: (1, "W", "FL", date(2020, 1, 1)),  # another specialty billing 99213 in FL
    W2: (1, "W", "FL", date(2020, 1, 1)),
    W3: (1, "W", "FL", date(2020, 1, 1)),
}


def lookup(npis):
    return [(n, *NPPES[n]) for n in npis if n in NPPES]


def rows():
    out = []

    def add(npi, code, month, lines, price, patients=12):
        out.append((npi, npi, code, f"2023-{month:02d}", patients, lines, lines * price))

    # Typical peers: 99213 at $50, add-on code X at $0.10 (too cheap to price).
    for npi in (F2, F3, G1):
        for m in (1, 2, 3):
            add(npi, "99213", m, 10, 50.0)
            add(npi, "X", m, 10, 0.10)
    # F1: twice the peer price on 99213, a busy March, a third of visits at the top level.
    add(F1, "99213", 1, 10, 100.0)
    add(F1, "99213", 2, 10, 100.0)
    add(F1, "99213", 3, 30, 100.0)
    add(F1, "99215", 3, 25, 150.0)
    add(F1, "X", 1, 10, 500.0)  # would be a 5,000x price if X were priced
    for npi in (U1, NOT_IN_NPPES):
        for m in (1, 2, 3):
            add(npi, "99213", m, 10, 50.0)
    for npi in (W1, W2, W3):
        for m in (1, 2, 3):
            add(npi, "99213", m, 10, 80.0)
    for m in (1, 2, 3):
        add(ORG, "99213", m, 100, 5.0)  # would pull FL's 99213 median down if it were a peer
    add(SMALL, "99213", 1, 5, 50.0)
    add(SMALL, "99213", 2, 4, 50.0)
    add("M961997600", "99213", 1, 50, 50.0)
    add(F2, "99213", 1, 10, 50.0)  # a second row in the same month: summed
    out.append((F1, F1, "99213", "2022-06", 12, 999, 1.0))  # other year: ignored
    return out


@pytest.fixture
def con(tmp_path, monkeypatch):
    monkeypatch.setattr(billing, "MIN_PEERS", 3)
    monkeypatch.setattr(billing, "MIN_LINES", 10)
    monkeypatch.setattr(billing, "MIN_MONTHS", 2)
    monkeypatch.setattr(billing, "MIN_PAID", 100)
    monkeypatch.setattr(billing, "MIN_PEAK_MONTHS", 3)
    monkeypatch.setattr(billing, "MIN_PEAK_MEDIAN_PAID", 500)
    monkeypatch.setattr(billing, "MIN_CODE_PEERS", 3)
    monkeypatch.setattr(billing, "MIN_VISIT_LINES", 20)
    path = tmp_path / "spending.parquet"
    c = duckdb.connect()
    c.execute(
        """CREATE TABLE t (BILLING_PROVIDER_NPI_NUM VARCHAR, SERVICING_PROVIDER_NPI_NUM VARCHAR,
                          HCPCS_CODE VARCHAR, CLAIM_FROM_MONTH VARCHAR, TOTAL_PATIENTS BIGINT,
                          TOTAL_CLAIM_LINES BIGINT, TOTAL_PAID DOUBLE)"""
    )
    c.executemany("INSERT INTO t VALUES (?, ?, ?, ?, ?, ?, ?)", rows())
    c.execute(f"COPY t TO '{path}' (FORMAT parquet)")
    con = coverage.open_spending(path)
    billing.build(con, 2023, lookup)
    return con


def feature_rows(con):
    cols = [d[0] for d in con.execute("SELECT * FROM features").description]
    return {r[0]: dict(zip(cols, r)) for r in con.execute("SELECT * FROM features").fetchall()}


def test_assessment_and_peer_groups(con):
    f = feature_rows(con)
    assert len(f) == 12  # every provider in the year gets a row
    assert f[F1]["peer_group"] == "T person FL" and f[F1]["not_assessed"] is None
    assert f[G1]["peer_group"] == "T person US"
    # The organisation is alone among T organisations: too few peers.
    assert f[ORG]["specialty"] == "T org" and f[ORG]["not_assessed"] == "fewer than 3 peers"
    assert f[U1]["not_assessed"] == "fewer than 3 peers" and f[U1]["peer_group"] is None
    assert f[NOT_IN_NPPES]["not_assessed"] == "not in NPPES"
    assert f["M961997600"]["not_assessed"] == "not a valid NPI"
    assert f[SMALL]["not_assessed"] == "fewer than 10 claim lines"


def test_feature_values(con):
    f1 = feature_rows(con)[F1]
    assert f1["year"] == 2023 and f1["lines"] == 85  # 2022 row left out
    # Only 99213 is priced (X's median is under $1; 99215 has one biller).
    # FL's 99213 billers, any specialty: F1 $100, F2 $50, F3 $50, W1-W3 $80;
    # median $80. (Against its T peers alone it would be $50, a ratio of 2.)
    assert f1["paid_vs_peers"] == pytest.approx(100 / 80)
    assert f1["priced_lines"] == 50
    # 99213 brings 36% of F1's money ($5,000 of $13,750): its own ratio counts.
    assert f1["max_code_price_ratio"] == pytest.approx(100 / 80)
    assert f1["top_level_visit_share"] == pytest.approx(25 / 75)
    # Money by month: Jan $6,000, Feb $1,000, Mar $6,750 (median $6,000).
    assert f1["peak_month_ratio"] == pytest.approx(6750 / 6000)
    assert f1["distinct_codes"] == 3
    assert f1["top_code_share"] == pytest.approx(50 / 85)
    assert f1["tenure_years"] == pytest.approx(10.0, abs=0.01)
    assert f1["lines_per_patient"] == pytest.approx(85 / 60)
    # By code, in FL: 99213's median is 30 lines per 36 patients (F2, F3, W1-W3),
    # X's the same (F2, F3); 99215 has one biller and is left out. F1 has
    # 60 lines on those codes where its 48 patients would have 40.
    assert f1["lines_vs_peers"] == pytest.approx(60 / 40)
    assert feature_rows(con)[G1]["lines_vs_peers"] is None  # alone in GA


def test_no_price_without_enough_billers_in_the_state(con):
    # G1 is alone in GA: its peer group is national, but prices are by state.
    g1 = feature_rows(con)[G1]
    assert g1["peer_group"] == "T person US"
    assert g1["paid_vs_peers"] is None and g1["priced_lines"] == 0


def test_report_names_no_provider(con, tmp_path):
    text = billing.render(con, 2023, tmp_path / "billing-2023.parquet")
    for npi in (F1, F2, F3, G1, U1, NOT_IN_NPPES, SMALL, ORG):
        assert npi not in text
    assert "fewer than 3 peers" in text


def test_peak_month_needs_enough_months(con, monkeypatch):
    # Every provider here bills in 3 months: too few for a typical month.
    monkeypatch.setattr(billing, "MIN_PEAK_MONTHS", 4)
    billing.build(con, 2023, lookup)
    assert all(r["peak_month_ratio"] is None for r in feature_rows(con).values())


def test_peak_month_needs_a_real_typical_month(con, monkeypatch):
    # F1's median month is $6,000: above this floor it gets no ratio.
    monkeypatch.setattr(billing, "MIN_PEAK_MEDIAN_PAID", 6001)
    billing.build(con, 2023, lookup)
    assert feature_rows(con)[F1]["peak_month_ratio"] is None


def test_small_payments_not_assessed(con, monkeypatch):
    # Peers are paid $1,500 (F3, G1) to $2,000 (F2); F1 $13,750.
    monkeypatch.setattr(billing, "MIN_PAID", 1_600)
    billing.build(con, 2023, lookup)
    f = feature_rows(con)
    assert f[F3]["not_assessed"] == "paid less than $1,600"
    # F2 is paid enough, but with F3 and G1 gone it has too few peers.
    assert f[F2]["not_assessed"] == "fewer than 3 peers"


def test_max_code_price_ignores_minor_codes(con, monkeypatch):
    # With a 50% minimum, F1's 99213 (36% of its money) is too minor to count.
    monkeypatch.setattr(billing, "MAX_CODE_MIN_SHARE", 0.5)
    billing.build(con, 2023, lookup)
    f1 = feature_rows(con)[F1]
    assert f1["max_code_price_ratio"] is None
    assert f1["paid_vs_peers"] == pytest.approx(100 / 80)
