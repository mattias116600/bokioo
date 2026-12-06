#!/usr/bin/env bash
# Apply all migrations to a throwaway local Postgres database and run the tests.
# Usage: PGHOST=/tmp PGPORT=5433 PGUSER=postgres ./supabase/tests/run_local.sh
set -euo pipefail
cd "$(dirname "$0")/.."
DB=${DB:-bokioo_test}
psql -q -d postgres -c "drop database if exists $DB" -c "create database $DB"
psql -q -d postgres -c "do \$\$ begin if not exists (select from pg_roles where rolname='anon') then create role anon nologin; create role authenticated nologin; create role service_role nologin bypassrls; end if; end \$\$"
sed '/^create role/d' tests/00_supabase_stub.sql | psql -q -v ON_ERROR_STOP=1 -d "$DB"
for f in migrations/*.sql; do psql -q -v ON_ERROR_STOP=1 -d "$DB" -f "$f"; done
psql -q -t -v ON_ERROR_STOP=1 -d "$DB" -f tests/01_security_and_booking_tests.sql 2>&1 | sed "/^\s*$/d"
