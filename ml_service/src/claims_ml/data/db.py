"""Connection to the web app's Postgres database.

The web app owns every table (Ecto migrations); this package only reads and
writes rows. For now it uses the web app's own login (ML_PLAN decision 3,
relaxed 2026-12-02); it gets its own limited login before real data.
"""

import os

import psycopg

DEFAULT_URL = "postgresql://postgres:postgres@localhost/medicaid_claims_checker_dev"


def database_url() -> str:
    return os.environ.get("ML_DATABASE_URL", DEFAULT_URL)


def connect() -> psycopg.Connection:
    return psycopg.connect(database_url())
