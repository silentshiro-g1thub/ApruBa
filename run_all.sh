#!/usr/bin/env bash
# Usage: ./run_all.sh [database]   (creates/overwrites the database)
set -euo pipefail
DB=${1:-qcu_rooms_test}
if [[ ! "$DB" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
  echo "Invalid database identifier: $DB" >&2
  exit 1
fi
cd "$(dirname "$0")"
psql -X -v ON_ERROR_STOP=1 -qc "drop database if exists \"$DB\"" -c "create database \"$DB\""
for f in 01_schema.sql 02_logic.sql 03_availability.sql 04_security_and_jobs.sql tests/10_seed_qcu.sql tests/20_edge_cases.sql data/01_new_academic_building.sql data/01_new_academic_building.sql tests/40_new_academic_building.sql; do
  psql -X -v ON_ERROR_STOP=1 -d "$DB" -f "$f"
done
