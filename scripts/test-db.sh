#!/usr/bin/env bash
# Database verification on a THROWAWAY Postgres.
#
# 1. creates a fresh database,
# 2. loads supabase/tests/fixtures/*.sql (stand-ins for live-only objects),
# 3. applies every supabase/migrations/*.sql in order (each in one transaction),
# 4. re-applies the newest migration to prove it is safe to run twice,
# 5. runs every supabase/tests/*.sql (each wraps itself in BEGIN ... ROLLBACK).
#
# Required env: TEST_DATABASE_URL — a superuser connection to a disposable
# server, e.g. postgres://postgres:postgres@localhost:5432/postgres
# The script refuses Supabase-hosted URLs: it creates and drops databases.
set -euo pipefail

: "${TEST_DATABASE_URL:?TEST_DATABASE_URL is required (a disposable local Postgres)}"

case "$TEST_DATABASE_URL" in
  *supabase.co*|*supabase.com*|*pooler*)
    echo "Refusing to run: TEST_DATABASE_URL points at a Supabase-hosted database." >&2
    exit 2 ;;
esac

DB_NAME="${TEST_DB_NAME:-rro_verify_$$}"
PSQL=(psql -X -q -v ON_ERROR_STOP=1)
ADMIN_URL="$TEST_DATABASE_URL"
# point at the throwaway database via libpq's dbname parameter (works with
# both plain URLs and ones that already carry query parameters)
case "$TEST_DATABASE_URL" in
  *\?*) TEST_URL="${TEST_DATABASE_URL}&dbname=$DB_NAME" ;;
  *)    TEST_URL="${TEST_DATABASE_URL}?dbname=$DB_NAME" ;;
esac

cleanup() { "${PSQL[@]}" "$ADMIN_URL" -c "drop database if exists $DB_NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

"${PSQL[@]}" "$ADMIN_URL" -c "drop database if exists $DB_NAME" -c "create database $DB_NAME" >/dev/null

shopt -s nullglob
for f in supabase/tests/fixtures/*.sql; do
  echo "· fixture  $(basename "$f")"
  "${PSQL[@]}" "$TEST_URL" -f "$f" >/dev/null
done

migrations=(supabase/migrations/*.sql)
for f in "${migrations[@]}"; do
  echo "· migrate  $(basename "$f")"
  "${PSQL[@]}" "$TEST_URL" --single-transaction -f "$f" >/dev/null 2>&1 \
    || { echo "  migration failed: $f" >&2; "${PSQL[@]}" "$TEST_URL" --single-transaction -f "$f"; exit 1; }
done

latest="${migrations[-1]}"
echo "· re-apply $(basename "$latest") (idempotency)"
"${PSQL[@]}" "$TEST_URL" --single-transaction -f "$latest" >/dev/null 2>&1 \
  || { echo "  re-applying the newest migration failed" >&2; exit 1; }

status=0
for t in supabase/tests/*.sql; do
  echo "· test     $(basename "$t")"
  if out=$("${PSQL[@]}" "$TEST_URL" -t -f "$t" 2>&1); then
    passes=$(grep -c 'PASS ' <<<"$out" || true)
    echo "  ✓ $passes checks passed"
  else
    status=1
    grep -E 'PASS |FAIL |ERROR' <<<"$out" | sed -E 's/^psql:[^ ]+ (NOTICE|ERROR):  /  /' >&2
  fi
done
exit $status
