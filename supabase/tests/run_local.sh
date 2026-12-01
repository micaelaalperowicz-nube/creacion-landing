#!/usr/bin/env bash
# Ejecuta todas las pruebas LOCALES de la integración Meta → CRM (no toca Supabase).
# Requiere: Postgres 16+ accesible (PGHOST/PGPORT/PGUSER) y Node 22+.
# Uso: PGHOST=/var/tmp/rvpg PGPORT=5433 PGUSER=postgres bash supabase/tests/run_local.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
DB=rv_meta_test
OUT=$(mktemp)
trap 'rm -f "$OUT"' EXIT

echo "== 1/2 Edge Function (node:test, Meta y Supabase simulados)"
RV_PAYLOAD_OUT="$OUT" node --experimental-strip-types --test supabase/functions/rv-meta-sync/lib.test.ts

echo "== 2/2 Migraciones + ingesta + permisos + embudo (Postgres local)"
psql -v ON_ERROR_STOP=1 -q -c "drop database if exists $DB" -c "create database $DB"
for f in supabase/tests/00_local_supabase_stubs.sql supabase/migrations/*.sql; do
  psql -v ON_ERROR_STOP=1 -q -d "$DB" -f "$f" >/dev/null
done
psql -v ON_ERROR_STOP=1 -q -d "$DB" -v payload="$(cat "$OUT")" -f supabase/tests/10_meta_ingest_funnel_test.sql 2>&1 | grep -E "OK  |FALL|ERROR|TODAS"
psql -q -c "drop database $DB"
