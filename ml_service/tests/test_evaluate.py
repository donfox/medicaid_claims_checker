from datetime import date

import duckdb
import numpy as np
import pytest

from claims_ml.training import evaluate as ev


@pytest.fixture
def con():
    c = duckdb.connect()
    # 10 providers; scores rise with the number, ml and baseline in opposite orders.
    c.execute("CREATE TEMP TABLE s2023 (npi VARCHAR, ml_score DOUBLE, baseline_score DOUBLE)")
    c.executemany("INSERT INTO s2023 VALUES (?, ?, ?)",
                  [(f"P{i}", i / 9, (9 - i) / 9) for i in range(10)])
    ev.midrank(c, "s2023", ["ml_score", "baseline_score"])
    yield c
    c.close()


def test_midrank_shares_ties():
    c = duckdb.connect()
    c.execute("CREATE TEMP TABLE t (npi VARCHAR, s DOUBLE)")
    c.executemany("INSERT INTO t VALUES (?, ?)", [("a", 0.0), ("b", 1.0), ("c", 1.0), ("d", 2.0)])
    ev.midrank(c, "t", ["s"])
    got = dict(c.execute("SELECT npi, s_pct FROM t").fetchall())
    assert got == {"a": 0.0, "b": 0.5, "c": 0.5, "d": 1.0}


def test_leie_labels_leave_out_already_excluded_and_other_groups(con):
    ev.load_leie(con, [
        ("P9", "recorded", date(2025, 3, 1), "1128a1"),    # excluded later, billing-related
        ("P8", "recorded", date(2024, 6, 1), "1128b4"),    # excluded later, licence
        ("P7", "recorded", date(2021, 1, 1), "1128a1"),    # already excluded: never counted
        ("P6", "name_match", date(2025, 1, 1), "1128a1"),  # name match only
        ("P5", "name_match", date(2019, 1, 1), "1128b4"),  # recorded later on another entry:
        ("P5", "recorded", date(2024, 2, 1), "1128a1"),    # earliest date wins, so already excluded
    ])
    ev.leie_labels(con, 2023, recorded=True, billing_only=None)
    lab = dict(con.execute("SELECT npi, label FROM lab").fetchall())
    assert lab["P9"] == 1 and lab["P8"] == 1
    assert "P7" not in lab and "P5" not in lab and "P6" not in lab  # P6: another group
    assert sum(lab.values()) == 2 and len(lab) == 7

    ev.leie_labels(con, 2023, recorded=True, billing_only=True)
    lab = dict(con.execute("SELECT npi, label FROM lab").fetchall())
    assert lab.get("P9") == 1 and "P8" not in lab

    ev.leie_labels(con, 2023, recorded=False, billing_only=None)
    lab = dict(con.execute("SELECT npi, label FROM lab").fetchall())
    assert lab == {**{f"P{i}": 0 for i in range(5)}, "P6": 1}


def test_leie_check_ranks_positives(con):
    ev.load_leie(con, [("P9", "recorded", date(2025, 1, 1), "1128a1"),
                       ("P8", "recorded", date(2025, 1, 1), "1128a1")])
    r = ev.leie_check(con, 2023, np.random.default_rng(0))
    assert r["pos"] == 2 and r["n"] == 10
    # The two highest by ml_score: they outrank nearly everyone; by baseline, nearly no one.
    assert r["model"]["auc"] > 0.9 > 0.1 > r["baseline"]["auc"]
    assert r["model"]["top1"] == 1  # only the very top provider reaches 0.99


def test_auc_range_brackets_the_mean():
    auc, lo, hi = ev.auc_with_range(np.array([0.2, 0.6, 0.9, 0.7]), np.random.default_rng(0))
    assert lo <= auc <= hi and auc == pytest.approx(0.6)
    assert all(np.isnan(v) for v in ev.auc_with_range(np.array([]), np.random.default_rng(0)))


def test_fmt_value():
    assert ev.fmt_value("top_code_share", 0.994) == "99%"
    assert ev.fmt_value("paid_vs_peers", 5.04) == "5.0×"
    assert ev.fmt_value("patients", 12345.0) == "12,345"
    assert ev.fmt_value("tenure_years", None) == "–"
