"""Save a trained BillingPatternAnomalyModel as a numbered version.

ML Phase 2, step 6 (docs/ML_PLAN.md). Takes the year's trained model
(claims-ml-anomaly) and its evaluation (claims-ml-evaluate) and:

1. copies the model file to artifacts/billing-pattern-anomaly-v<N>.joblib
   (never overwriting one) and records its SHA-256;
2. records everything needed to rebuild it: the HHS file's release and
   SHA-256, the features file's SHA-256, the seed, the library versions and
   every feature and model setting;
3. records the evaluation's aggregate numbers (no provider is named);
4. writes artifacts/billing-pattern-anomaly-v<N>.json with all of that, and
   inserts the ml_model_versions row as `candidate`.

The model card (docs/models/billing-pattern-anomaly-v<N>.md, in git) must be
written first: a version without one is refused. A version becomes `active`
only after its card is reviewed; nothing here does that.

Usage:  uv run claims-ml-save-version --version 1 [--year 2023]
"""

import argparse
import hashlib
import json
import shutil
from datetime import date
from pathlib import Path

import duckdb
import numpy
import scipy
import sklearn
from psycopg.types.json import Jsonb

from claims_ml.features import baseline, billing
from claims_ml.models import billing_anomaly as ba
from claims_ml.sources import db
from claims_ml.sources.coverage import REPORTS_DIR
from claims_ml.sources.download import TARGET

REPO_ROOT = Path(__file__).resolve().parents[4]
CARD_DIR = REPO_ROOT / "docs" / "models"
SLUG = "billing-pattern-anomaly"


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def settings(year: int, trained_meta: dict, features_path: Path, data_manifest: dict) -> dict:
    return {
        "inputs": ba.INPUTS,
        "features": billing.FEATURES,
        "seed": ba.SEED,
        "trees": ba.N_TREES,
        "data": {
            "file": TARGET.name,
            "release": data_manifest.get("release") or data_manifest.get("last_modified"),
            "sha256": data_manifest.get("sha256"),
            "years": [year],
        },
        "features_file": {"file": features_path.name, "sha256": sha256(features_path)},
        "libraries": {"scikit_learn": sklearn.__version__, "numpy": numpy.__version__,
                      "scipy": scipy.__version__, "duckdb": duckdb.__version__},
        "trained_with": {k: trained_meta.get(k) for k in ("scikit_learn", "trained_on")},
        "feature_settings": {
            "MIN_PEERS": billing.MIN_PEERS, "MIN_LINES": billing.MIN_LINES,
            "MIN_MONTHS": billing.MIN_MONTHS, "MIN_CODE_PEERS": billing.MIN_CODE_PEERS,
            "MIN_PRICE": billing.MIN_PRICE,
            "peer_group": "NPPES taxonomy + person/organisation, in state or US",
        },
        "baseline_settings": {"DIRECTION": baseline.DIRECTION, "FAMILY": baseline.FAMILY,
                              "REASON_PERCENTILE": baseline.REASON_PERCENTILE,
                              "MIN_FEATURE_PEERS": baseline.MIN_FEATURE_PEERS},
        "model_settings": {"LOG_SCALE": sorted(ba.LOG_SCALE), "MIN_SPREAD": ba.MIN_SPREAD,
                           "RANK_FEATURES": sorted(ba.RANK_FEATURES), "RANK_CLIP": ba.RANK_CLIP,
                           "REASON_Z": ba.REASON_Z},
    }


def results(features_path: Path, evaluation: dict) -> dict:
    total, assessed = duckdb.connect().execute(
        f"""SELECT count(*), count(*) FILTER (WHERE not_assessed IS NULL)
            FROM read_parquet('{features_path}')"""
    ).fetchone()
    return {"providers": total, "assessed": assessed, "evaluation": evaluation}


def insert_version(pg, record: dict) -> int:
    with pg.cursor() as cur:
        cur.execute(
            """INSERT INTO ml_model_versions
                 (model_name, version, status, data_years, trained_on, artifact, artifact_sha256,
                  model_card, settings, results, inserted_at, updated_at)
               VALUES (%s, %s, 'candidate', %s, %s, %s, %s, %s, %s, %s, now(), now())
               RETURNING id""",
            (record["model_name"], record["version"], record["data_years"], record["trained_on"],
             record["artifact"], record["artifact_sha256"], record["model_card"],
             Jsonb(record["settings"]), Jsonb(record["results"])),
        )
        return cur.fetchone()[0]


def save(pg, version: int, year: int, artifacts_dir: Path, features_dir: Path, reports_dir: Path,
         card_dir: Path, data_manifest_path: Path) -> dict:
    """Copy the model, build the record, insert the row; returns the record. Commits nothing:
    the caller commits (main) or rolls back (tests)."""
    card = card_dir / f"{SLUG}-v{version}.md"
    if not card.exists():
        raise SystemExit(f"Write the model card first: {card}")
    trained = artifacts_dir / f"billing-anomaly-{year}.joblib"
    evaluation_path = reports_dir / f"evaluation-{year}.json"
    features_path = features_dir / f"billing-{year}.parquet"
    for p, cmd in [(trained, "claims-ml-anomaly"), (evaluation_path, "claims-ml-evaluate"),
                   (features_path, "claims-ml-features")]:
        if not p.exists():
            raise SystemExit(f"{p} not found. Run: uv run {cmd} --year {year}")
    target = artifacts_dir / f"{SLUG}-v{version}.joblib"
    if target.exists():
        raise SystemExit(f"{target.name} already exists: versions are never overwritten")

    trained_meta = json.loads(trained.with_suffix(".json").read_text())
    manifest = json.loads(data_manifest_path.read_text()) if data_manifest_path.exists() else {}
    record = {
        "model_name": ba.MODEL_NAME,
        "version": version,
        "status": "candidate",
        "data_years": [year],
        "trained_on": trained_meta.get("trained_on") or date.today().isoformat(),
        "artifact": target.name,
        "artifact_sha256": sha256(trained),
        "model_card": str(card.relative_to(card_dir.parents[1])),
        "settings": settings(year, trained_meta, features_path, manifest),
        "results": results(features_path, json.loads(evaluation_path.read_text())),
    }
    record["id"] = insert_version(pg, record)  # fails on a duplicate version before any file is written
    shutil.copy2(trained, target)
    target.with_suffix(".json").write_text(json.dumps(record, indent=2, default=str) + "\n")
    return record


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description="Save a trained BillingPatternAnomalyModel as a version")
    parser.add_argument("--version", type=int, required=True)
    parser.add_argument("--year", type=int, default=2023)
    args = parser.parse_args(argv)
    with db.connect() as pg:
        record = save(pg, args.version, args.year, ba.ARTIFACTS_DIR, billing.FEATURES_DIR, REPORTS_DIR,
                      CARD_DIR, TARGET.with_suffix(".json"))
        pg.commit()
    print(f"Saved {record['model_name']} v{record['version']} as candidate "
          f"(ml_model_versions id {record['id']}): {record['artifact']}, card {record['model_card']}")


if __name__ == "__main__":
    main()
