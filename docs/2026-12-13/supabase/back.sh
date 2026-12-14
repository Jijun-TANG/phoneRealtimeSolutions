#!/bin/bash
# The way back: all that the hosted database holds now, into a new database beside the old one on this Mac. Nothing is
# overwritten or deleted (a try that move.sh refuses leaves an empty database behind). From the repository root, both
# relays stopped, `docker compose up -d` done:
#
#   NEW_DATABASE_URL='<the hosted address, as for move.sh>' bash docs/2026-12-13/supabase/back.sh
#
# LOCAL: the server on this Mac, without a database name, when it is not the one of docker-compose.yml.
set -eo pipefail
cd "$(dirname "$0")"
export OLD_DATABASE_URL=${NEW_DATABASE_URL:?is the hosted address to copy from}
name=askrelay_back_$(date +%Y%m%d_%H%M%S)
export NEW_DATABASE_URL=${LOCAL:-postgresql://askrelay:askrelay@127.0.0.1:5432}/$name

(cd ../../../relay-py && DATABASE_URL=$NEW_DATABASE_URL uv run python - <<'PY')
"""Make the database, then its tables with the migrations of this repository."""
import asyncio

import psycopg

from app import config
from app.store import db

server, _, name = config.DATABASE_URL.rpartition("/")
with psycopg.connect(f"{server}/postgres", autocommit=True) as conn:
    conn.execute(f"create database {name}")
asyncio.run(db.migrate())
PY

bash move.sh
echo "The database is called $name: put that name at the end of the local DATABASE_URL in .env."
