import json

import duckdb
import psycopg
import pytest

from claims_ml.training import save_version as sv

TEST_DB = "postgresql://postgres:postgres@localhost/medicaid_claims_checker_test"


@pytest.fixture
def pg():
    try:
        conn = psycopg.connect(TEST_DB)
    except psycopg.OperationalError:
        pytest.skip("test database not reachable")
    with conn.cursor() as cur:
        cur.execute("SELECT to_regclass('ml_model_versions')")
        if cur.fetchone()[0] is None:
            pytest.skip("ml_model_versions not migrated in the test database")
        cur.execute("DELETE FROM ml_model_versions WHERE model_name = 'BillingPatternAnomalyModel'")
    yield conn
    conn.rollback()
    conn.close()


@pytest.fixture
def dirs(tmp_path):
    d = {k: tmp_path / k for k in ("artifacts", "features", "reports", "repo/docs/models")}
    for p in d.values():
        p.mkdir(parents=True)
    (d["artifacts"] / "billing-anomaly-2023.joblib").write_bytes(b"model bytes")
    (d["artifacts"] / "billing-anomaly-2023.json").write_text(
        json.dumps({"scikit_learn": "1.9.1", "trained_on": "2026-12-07"}))
    (d["reports"] / "evaluation-2023.json").write_text(json.dumps({"year": 2023, "top_n": {"providers": 25}}))
    duckdb.connect().execute(
        f"""COPY (SELECT * FROM (VALUES ('1', NULL), ('2', 'fewer than 100 claim lines'))
                  t(npi, not_assessed)) TO '{d["features"] / "billing-2023.parquet"}' (FORMAT parquet)"""
    )
    manifest = tmp_path / "medicaid-provider-spending.json"
    manifest.write_text(json.dumps({"release": "2026-02-09", "sha256": "abc"}))
    d["manifest"] = manifest
    return d


def run(pg, dirs, version=1):
    return sv.save(pg, version, 2023, dirs["artifacts"], dirs["features"], dirs["reports"],
                   dirs["repo/docs/models"], dirs["manifest"])


def test_needs_a_model_card(pg, dirs):
    with pytest.raises(SystemExit, match="model card"):
        run(pg, dirs)


def test_saves_a_candidate(pg, dirs):
    (dirs["repo/docs/models"] / "billing-pattern-anomaly-v1.md").write_text("# card")
    rec = run(pg, dirs)
    assert rec["artifact_sha256"] == sv.sha256(dirs["artifacts"] / "billing-anomaly-2023.joblib")
    assert rec["model_card"] == "docs/models/billing-pattern-anomaly-v1.md"
    assert (dirs["artifacts"] / "billing-pattern-anomaly-v1.joblib").read_bytes() == b"model bytes"
    assert json.loads((dirs["artifacts"] / "billing-pattern-anomaly-v1.json").read_text())["version"] == 1
    with pg.cursor() as cur:
        cur.execute("""SELECT status, data_years, results->>'assessed', settings->'data'->>'release'
                       FROM ml_model_versions WHERE id = %s""", (rec["id"],))
        assert cur.fetchone() == ("candidate", [2023], "1", "2026-02-09")
    # Never overwritten.
    with pytest.raises(SystemExit, match="never overwritten"):
        run(pg, dirs)


def test_database_keeps_one_active_version(pg, dirs):
    for v in (1, 2):
        (dirs["repo/docs/models"] / f"billing-pattern-anomaly-v{v}.md").write_text("# card")
        run(pg, dirs, version=v)
    with pg.cursor() as cur:
        cur.execute("UPDATE ml_model_versions SET status = 'active' "
                    "WHERE model_name = 'BillingPatternAnomalyModel' AND version = 1")
        with pytest.raises(psycopg.errors.UniqueViolation):
            cur.execute("UPDATE ml_model_versions SET status = 'active' "
                        "WHERE model_name = 'BillingPatternAnomalyModel' AND version = 2")
