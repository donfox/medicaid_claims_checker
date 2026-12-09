import duckdb
import numpy as np
import pytest

from claims_ml.features.billing import FEATURES
from claims_ml.models import billing_anomaly as ba

TYPICAL = {
    "patients": 100.0, "lines_vs_peers": 1.2, "paid_vs_peers": 1.0, "max_code_price_ratio": 1.0, "peak_month_ratio": 1.5,
    "distinct_codes": 5.0, "top_code_share": 0.5, "tenure_years": 17.0,
}


def provider(npi, state="FL", group="T person FL", not_assessed=None, **values):
    row = {"npi": npi, "year": 2023, "taxonomy": "T", "specialty": "T person", "state": state, "peer_group": group,
           "not_assessed": not_assessed}
    return row | TYPICAL | values


def rows():
    rng = np.random.default_rng(1)
    out = []
    for i in range(200):  # ordinary peers with a little spread
        out.append(provider(
            f"P{i:03d}",
            patients=float(rng.integers(80, 120)),
            lines_vs_peers=1.2,  # all the same: MAD 0, spread falls to the floor
            paid_vs_peers=float(np.exp(rng.normal(0, 0.1))),
            max_code_price_ratio=float(np.exp(rng.normal(0, 0.1))),
            peak_month_ratio=float(1.5 + rng.random() / 5),
            tenure_years=17.0 if i % 2 else 16.5,
        ))
    out.append(provider("PRICEY", paid_vs_peers=20.0, max_code_price_ratio=8.0, lines_vs_peers=3.0))
    out.append(provider("ONECODE", max_code_price_ratio=12.0))  # average price normal
    out.append(provider("CHEAP", paid_vs_peers=0.05))
    out.append(provider("NEW", tenure_years=0.5))
    out.append(provider("OUT", not_assessed="fewer than 100 claim lines", paid_vs_peers=99.0))
    return out


@pytest.fixture
def built(tmp_path):
    path = tmp_path / "billing-2023.parquet"
    cols = ["npi", "year", "taxonomy", "specialty", "state", "peer_group", "not_assessed", *FEATURES]
    c = duckdb.connect()
    c.execute(
        "CREATE TABLE f (npi VARCHAR, year INTEGER, taxonomy VARCHAR, specialty VARCHAR, state VARCHAR, "
        "peer_group VARCHAR, not_assessed VARCHAR, " + ", ".join(f"{f} DOUBLE" for f in FEATURES) + ")"
    )
    c.executemany(f"INSERT INTO f VALUES ({', '.join('?' * len(cols))})",
                  [[r[k] for k in cols] for r in rows()])
    c.execute(f"COPY f TO '{path}' (FORMAT parquet)")
    con = duckdb.connect()
    model = ba.build(con, path)
    return con, model, path


def get(con, npi):
    cols = [d[0] for d in con.execute("SELECT * FROM anomaly").description]
    return dict(zip(cols, con.execute("SELECT * FROM anomaly WHERE npi = ?", [npi]).fetchone()))


def test_inputs(built):
    con, _, _ = built
    pricey, cheap, new = get(con, "PRICEY"), get(con, "CHEAP"), get(con, "NEW")
    # The floor: 3.0 vs every peer at 1.2 is ln(2.5)/0.223 spreads, not infinite.
    assert pricey["z_lines_vs_peers"] == pytest.approx(np.log(3.0 / 1.2) / 0.223, rel=1e-3)
    # Price counts once: the larger of paid_vs_peers and max_code_price_ratio.
    assert pricey["z_price"] == pytest.approx(np.log(20.0) / 0.223, rel=0.05)
    onecode = get(con, "ONECODE")
    assert onecode["z_price"] > 10
    assert [r["feature"] for r in onecode["reasons"]] == ["max_code_price_ratio"]
    # Low prices are not unusual here.
    assert cheap["z_price"] == 0
    # Tenure by rank: the newest is capped near 3.09, however new.
    assert new["z_tenure_years"] == pytest.approx(3.09, abs=0.01)
    assert get(con, "P001")["z_tenure_years"] < 1
    assert con.execute("SELECT count(*) FROM anomaly WHERE npi = 'OUT'").fetchone()[0] == 0
    assert [r["feature"] for r in pricey["reasons"]] == ["paid_vs_peers", "max_code_price_ratio", "lines_vs_peers"]


def test_scores(built):
    con, _, _ = built
    top = con.execute("SELECT npi FROM anomaly ORDER BY ml_score DESC LIMIT 2").fetchall()
    assert top[0][0] == "PRICEY"
    assert get(con, "PRICEY")["ml_score"] == pytest.approx(1.0)
    lo, hi = con.execute("SELECT min(ml_score), max(ml_score) FROM anomaly").fetchone()
    assert (lo, hi) == (0.0, 1.0)


def test_same_data_same_model(built):
    con, _, path = built
    again = duckdb.connect()
    ba.build(again, path)
    first = con.execute("SELECT npi, anomaly_score FROM anomaly ORDER BY npi").fetchall()
    second = again.execute("SELECT npi, anomaly_score FROM anomaly ORDER BY npi").fetchall()
    assert first == second


def test_report_names_no_provider(built, tmp_path):
    con, _, path = built
    from claims_ml.features import baseline
    bcon = duckdb.connect()
    baseline.build(bcon, path)
    bpath = tmp_path / "baseline-2023.parquet"
    bcon.execute(f"COPY baseline TO '{bpath}' (FORMAT parquet)")
    text = ba.render(con, 2023, ba.compare_with_baseline(con, bpath), tmp_path / "m.joblib")
    assert "Against the percentile baseline" in text
    for npi in ("PRICEY", "CHEAP", "NEW", "P001"):
        assert npi not in text
