#!/bin/sh
# Tests scripts/db/restore-check.sh with a roles.sql like the Supabase CLI's (role-only dump of a hosted project) that
# alters and grants a role the restore target does not have (03/12: the classi-staging restore proof stopped at
# "role ... does not exist"). Local throwaway databases and synthetic rows only.  Usage: sh supabase/tests/restore_roles_test.sh
set -u
T="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$T/../.." && pwd)"; RC="$REPO/scripts/db/restore-check.sh"
SOCK="${PGSOCK:-/var/tmp/pgc}"; PORT="${PGPORT:-54329}"
case "$SOCK" in
  /*) url() { echo "postgresql://postgres@/$1?host=$SOCK&port=$PORT"; } ;;
  *)  url() { echo "postgresql://postgres:${PGPASSWORD:-postgres}@$SOCK:$PORT/$1"; } ;;
esac
P="psql -X -h $SOCK -p $PORT -U postgres -q -v ON_ERROR_STOP=1"
TGT=ct_rr_tgt; R1=ct_rr_platform_role; R2=ct_rr_platform_member
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
pass=0; fail=0; ok() { echo "PASS: $1"; pass=$((pass + 1)); }; ko() { echo "FAIL: $1"; fail=$((fail + 1)); }
cleanup() { $P -c "drop database if exists $TGT" >/dev/null; $P -c "revoke set on parameter log_min_messages from $R1" >/dev/null 2>&1; for r in $R1 $R2; do $P -c "drop role if exists $r" >/dev/null 2>&1; done; }
fresh() { cleanup; $P -c "create database $TGT" >/dev/null
  $P -d $TGT -c "create schema auth; create table auth.users (id uuid primary key, phone text)" >/dev/null; }
mkbackup() { # $1 folder, $2 roles.sql content
  mkdir -p "$1"; printf '%s\n' "$2" > "$1/roles.sql"
  cat > "$1/schema.sql" <<'SQL'
create table public.profiles (id uuid primary key, name text not null);
SQL
  cat > "$1/data.sql" <<'SQL'
COPY auth.users (id, phone) FROM stdin;
00000000-0000-0000-0000-000000000001	+972500000001
00000000-0000-0000-0000-000000000002	+972500000002
\.
COPY public.profiles (id, name) FROM stdin;
00000000-0000-0000-0000-000000000001	synthetic-a
00000000-0000-0000-0000-000000000002	synthetic-b
\.
SQL
  printf 'auth.users|2\npublic.profiles|2\n' > "$1/counts.txt"
  ( cd "$1" && sha256sum *.sql counts.txt > SHA256SUMS ); }

# 1. roles.sql grants and alters roles the target lacks: they are created NOLOGIN first, the restore passes
fresh
mkbackup "$W/b1" "
SET default_transaction_read_only = off;

SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;

ALTER ROLE \"$R1\" SET \"statement_timeout\" TO '3s';

GRANT \"$R1\" TO \"$R2\" WITH INHERIT TRUE GRANTED BY \"postgres\";

RESET ALL;"
if TARGET_URL="$(url $TGT)" sh "$RC" "$W/b1" > "$W/log" 2>&1 && grep -q '^PASS: 2 tables' "$W/log"; then ok "a roles.sql with roles the target lacks: restore PASS"; else ko "missing roles: $(tail -2 "$W/log")"; fi
grep "created NOLOGIN first:" "$W/log" | grep -q "$R1" && grep "created NOLOGIN first:" "$W/log" | grep -q "$R2" && ! grep "created NOLOGIN first:" "$W/log" | grep -q statement_timeout && ok "the missing roles are named (not the setting name)" || { ko "missing roles not reported"; cat "$W/log"; }
[ "$($P -At -c "select count(*) from pg_roles where rolname in ('$R1','$R2') and not rolcanlogin")" = 2 ] && ok "they were created NOLOGIN" || ko "roles not created NOLOGIN"
grep -q -e synthetic -e '+97250' "$W/log" && ko "data in the output" || ok "the output shows no data"

# 2. a roles.sql whose roles all exist (and one it creates itself): nothing is pre-created
fresh
mkbackup "$W/b2" "
CREATE ROLE \"$R1\";
ALTER ROLE \"$R1\" WITH NOLOGIN;
ALTER ROLE \"postgres\" SET \"statement_timeout\" TO '8s';
RESET ALL;"
if TARGET_URL="$(url $TGT)" sh "$RC" "$W/b2" > "$W/log" 2>&1 && grep -q '^PASS: 2 tables' "$W/log" && ! grep -q 'created NOLOGIN' "$W/log"; then
  ok "roles that exist or that roles.sql creates: nothing pre-created, restore PASS"; else ko "existing roles: $(cat "$W/log")"; fi
$P -c "alter role postgres reset statement_timeout" >/dev/null

# 3. a damaged roles.sql still stops the restore (the pre-creation does not hide real errors)
fresh
mkbackup "$W/b3" "ALTER ROLE \"$R1\" SET \"no_such_setting_xyz\" TO 'x'; GRANT nonsense;"
if TARGET_URL="$(url $TGT)" sh "$RC" "$W/b3" > "$W/log" 2>&1; then ko "a broken roles.sql passed"; else ok "a broken roles.sql still fails the restore"; fi

# 4. the exact roles.sql of classi-staging on 03/12 (Supabase CLI 2.120.0): a parameter grant to a platform role the
#    target lacks (supabase_realtime_admin with Realtime off) is skipped like the CLI's other grants to its roles
fresh; $P -c "drop role if exists supabase_ct_realtime" >/dev/null 2>&1
mkbackup "$W/b4" "
SET default_transaction_read_only = off;

SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;

ALTER ROLE \"postgres\" SET \"statement_timeout\" TO '3s';

GRANT SET ON PARAMETER \"log_min_messages\" TO \"supabase_ct_realtime\";

RESET ALL;"
if TARGET_URL="$(url $TGT)" sh "$RC" "$W/b4" > "$W/log" 2>&1 && grep -q '^PASS: 2 tables' "$W/log"; then ok "a parameter grant to a platform role the target lacks: skipped, restore PASS"; else ko "parameter grant: $(cat "$W/log")"; fi
grep -q 'parameter grants to the platform.s own roles skipped .*: 1$' "$W/log" && ok "the skip is reported" || ko "skip not reported"
[ "$($P -At -c "select count(*) from pg_roles where rolname = 'supabase_ct_realtime'")" = 0 ] && ok "no platform role is invented for it" || ko "a platform role was created"
grep -q 'created NOLOGIN' "$W/log" && ko "the parameter name was taken for a role" || ok "the parameter name is not taken for a role"
$P -c "alter role postgres reset statement_timeout" >/dev/null

# 5. a parameter grant to an ordinary role the target lacks: the role is created, the grant applies
fresh
mkbackup "$W/b5" "GRANT SET ON PARAMETER \"log_min_messages\" TO \"$R1\";
RESET ALL;"
if TARGET_URL="$(url $TGT)" sh "$RC" "$W/b5" > "$W/log" 2>&1 && grep -q '^PASS: 2 tables' "$W/log" && grep "created NOLOGIN first:" "$W/log" | grep -q "$R1" && ! grep "created NOLOGIN first:" "$W/log" | grep -q log_min_messages; then
  ok "a parameter grant to an ordinary missing role: role created (not the parameter), restore PASS"; else ko "ordinary parameter grant: $(cat "$W/log")"; fi
$P -c "revoke set on parameter log_min_messages from $R1" >/dev/null 2>&1 || true

# 6. the backup's Auth is newer than the target's (03/12: 4 columns such as one_time_tokens.link_token_hash, CLI format
#    with quoted names): the proof adds them as text and loads every row; a real restore stops and names them
mkauth() { mkdir -p "$1"; printf 'RESET ALL;\n' > "$1/roles.sql"
  printf 'create table public.profiles (id uuid primary key, name text not null);\n' > "$1/schema.sql"
  cat > "$1/data.sql" <<'SQL'
SET session_replication_role = replica;

COPY "auth"."users" ("id", "phone", "ct_newer_col") FROM stdin;
00000000-0000-0000-0000-000000000001	+972500000001	x1
00000000-0000-0000-0000-000000000002	+972500000002	\N
\.

COPY "public"."profiles" ("id", "name") FROM stdin;
00000000-0000-0000-0000-000000000001	synthetic-a
00000000-0000-0000-0000-000000000002	synthetic-b
\.

RESET ALL;
SQL
  printf 'auth.users|2\npublic.profiles|2\n' > "$1/counts.txt"
  ( cd "$1" && sha256sum *.sql counts.txt > SHA256SUMS ); }
fresh; mkauth "$W/b6"
if TARGET_URL="$(url $TGT)" RESTORE_PROOF=1 sh "$RC" "$W/b6" > "$W/log" 2>&1 && grep -q '^PASS: 2 tables' "$W/log"; then ok "a newer Auth column, proof mode: added as text, every row loads (PASS)"; else ko "newer auth column (proof): $(cat "$W/log")"; fi
grep -q '^auth columns newer than the restore target.s Auth, added as text for the proof: users.ct_newer_col $' "$W/log" && ok "the added column is named" || ko "added column not reported"
grep -q -e synthetic -e '+97250' -e x1 "$W/log" && ko "data in the output" || ok "no data in the output"
fresh
if TARGET_URL="$(url $TGT)" sh "$RC" "$W/b6" > "$W/log" 2>&1; then ko "a real restore with an older Auth passed silently"
else grep -q "FAIL: the target's Auth is older than the backup's; columns it lacks: users.ct_newer_col" "$W/log" && ok "a real restore with an older Auth stops and names the column" || ko "real restore message: $(cat "$W/log")"; fi
[ "$($P -d $TGT -At -c "select count(*) from information_schema.columns where table_schema='auth' and column_name='ct_newer_col'")" = 0 ] && ok "a real restore changes nothing in the target's auth" || ko "auth changed on a real restore"

cleanup
echo "restore roles: $pass passed, $fail failed"
[ "$fail" = 0 ]
