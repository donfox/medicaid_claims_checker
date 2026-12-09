import duckdb
import pytest

from claims_ml.features import baseline
from claims_ml.features.billing import FEATURES

TYPICAL = {
    "patients": 100.0, "lines_vs_peers": 1.5, "paid_vs_peers": 1.0, "max_code_price_ratio": 1.0, "peak_month_ratio": 1.5,
    "distinct_codes": 5.0, "top_code_share": 0.5, "tenure_years": 10.0,
}


def provider(npi, state="FL", group="T person FL", not_assessed=None, **values):
    row = {"npi": npi, "year": 2023, "taxonomy": "T", "specialty": "T person", "state": state, "peer_group": group,
           "not_assessed": not_assessed}
    row |= TYPICAL | values
    return row


def rows():
    out = []
    # 20 FL peers; patients 1..20 so its percentile is easy to read.
    for i in range(20):
        out.append(provider(f"P{i:02d}", patients=float(i + 1), paid_vs_peers=1.0 + i / 100))
    # BIG: largest and broadest, nothing else unusual (size counts once).
    out.append(provider("BIG", patients=1000.0, distinct_codes=500.0))
    # PRICEY: largest too, and the highest prices.
    out.append(provider("PRICEY", patients=999.0, paid_vs_peers=9.0))
    # NEW: the newest provider.
    out.append(provider("NEW", tenure_years=0.5))
    # GA: alone in its state, ranked against every T provider.
    out.append(provider("GA", state="GA", group="T person US", paid_vs_peers=50.0))
    out.append(provider("OUT", not_assessed="fewer than 100 claim lines", paid_vs_peers=99.0))
    # Only two providers have a peak-month ratio: too few to rank.
    out[0]["peak_month_ratio"] = None
    for r in out[2:-3]:
        r["peak_month_ratio"] = None
    return out


@pytest.fixture
def con(tmp_path):
    path = tmp_path / "billing-2023.parquet"
    c = duckdb.connect()
    cols = ["npi", "year", "taxonomy", "specialty", "state", "peer_group", "not_assessed", *FEATURES]
    c.execute(
        "CREATE TABLE f (npi VARCHAR, year INTEGER, taxonomy VARCHAR, specialty VARCHAR, state VARCHAR, "
        "peer_group VARCHAR, not_assessed VARCHAR, " + ", ".join(f"{f} DOUBLE" for f in FEATURES) + ")"
    )
    c.executemany(f"INSERT INTO f VALUES ({', '.join('?' * len(cols))})",
                  [[r[k] for k in cols] for r in rows()])
    c.execute(f"COPY f TO '{path}' (FORMAT parquet)")
    con = duckdb.connect()
    baseline.build(con, path)
    return con


def get(con, npi):
    cols = [d[0] for d in con.execute("SELECT * FROM baseline").description]
    return dict(zip(cols, con.execute("SELECT * FROM baseline WHERE npi = ?", [npi]).fetchone()))


def test_percentiles(con):
    big = get(con, "BIG")
    assert big["pct_patients"] == pytest.approx(1.0)
    assert get(con, "P00")["pct_patients"] == pytest.approx(0.0)
    # A value every peer shares sits mid-table, not at the top.
    assert get(con, "P05")["pct_top_code_share"] == pytest.approx(0.5)
    # Tenure counts from the low end: the newest provider is at the top.
    assert get(con, "NEW")["pct_tenure_years"] == pytest.approx(1.0)


def test_size_counts_once(con):
    big, pricey = get(con, "BIG"), get(con, "PRICEY")
    assert big["pct_distinct_codes"] == pytest.approx(1.0)
    # BIG's second family is ordinary, so it scores below PRICEY.
    assert big["baseline_score"] < pricey["baseline_score"]
    assert pricey["baseline_score"] > 0.97
    assert {r["feature"] for r in big["reasons"]} == {"patients", "distinct_codes"}


def test_us_group_and_exclusions(con):
    ga = get(con, "GA")
    assert ga["pct_paid_vs_peers"] == pytest.approx(1.0)  # above every T provider
    assert ga["reasons"][0]["peers"] == 24                 # all assessed T providers
    assert con.execute("SELECT count(*) FROM baseline WHERE npi = 'OUT'").fetchone()[0] == 0
    # Fewer than MIN_FEATURE_PEERS values: not ranked.
    assert get(con, "P01")["pct_peak_month_ratio"] is None


def test_report_names_no_provider(con, tmp_path):
    text = baseline.render(con, 2023, tmp_path / "baseline-2023.parquet")
    assert "Percentile baseline, 2023" in text
    for npi in ("BIG", "PRICEY", "NEW", "P01"):
        assert npi not in text
