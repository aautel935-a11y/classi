#!/bin/sh
# Restores a backup made by backup.sh into a TARGET database that is not production (a new Supabase project, a
# staging project, or a local one), then compares row counts with the backup's counts.txt. Prints counts only.
# Usage:  TARGET_URL='postgresql://...' sh scripts/db/restore-check.sh /safe/folder/classi-backup-<stamp>
# DATA_ONLY=1: the target already has the schema (all migrations applied): its public tables are emptied (rows the
# migrations insert, such as default settings) and data.sql is loaded. Never on production (checked below).
set -eu
. "$(dirname "$0")/guard.sh"
DIR="${1:?usage: TARGET_URL=... sh scripts/db/restore-check.sh <backup folder>}"
: "${TARGET_URL:?set TARGET_URL (not printed)}"
check_url "$TARGET_URL"
is_prod "$TARGET_URL" && { echo "refusing: TARGET_URL is the production project"; exit 2; }
need psql
( cd "$DIR" && sha256sum -c --quiet SHA256SUMS ) || { echo "FAIL: checksums do not match: the backup is damaged"; exit 1; }
# A target that already holds accounts is treated as live data: refuse (a restore replaces or empties tables).
users=$(psql "$TARGET_URL" -At -v ON_ERROR_STOP=1 -c "select count(*) from auth.users")
if [ "$users" -gt 20 ] && [ "${FORCE_NONEMPTY:-}" != 1 ]; then echo "refusing: the target already has $users accounts"; exit 2; fi
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
echo "restoring into $(host_of "$TARGET_URL") ..."
if [ "${DATA_ONLY:-}" = 1 ]; then
  psql "$TARGET_URL" --single-transaction -v ON_ERROR_STOP=1 -q -c "do \$\$ declare t text; begin
      select string_agg(format('%I.%I', schemaname, tablename), ', ') into t from pg_tables where schemaname = 'public';
      if t is not null then execute 'truncate ' || t || ' cascade'; end if; end \$\$;" \
    -c 'set session_replication_role = replica' -f "$DIR/data.sql" >/dev/null
else
  set -- --single-transaction -v ON_ERROR_STOP=1 -q
  if [ -f "$DIR/roles.sql" ]; then
    # roles.sql (Supabase CLI) alters and grants roles of the hosted project; a role the target does not have (one
    # the hosted platform adds, newer than the local image) is created first as NOLOGIN, by name only (03/12: the
    # staging restore proof stopped at "role ... does not exist")
    # The CLI skips grants to the platform's reserved roles ("GRANT "x" TO "supabase_..."") but not parameter grants
    # ("GRANT SET ON PARAMETER "log_min_messages" TO "supabase_realtime_admin"", 03/12): skip those the same way.
    # Platform settings only, no data; the stored file is unchanged (a filtered copy is applied).
    RES='anon|authenticated|authenticator|cli_login_[^"]*|dashboard_user|pgbouncer|postgres|service_role|supabase_[^"]*|pgsodium_keyholder|pgsodium_keyiduser|pgsodium_keymaker|pgtle_admin'
    sed -E "s/^GRANT .* ON PARAMETER .* TO \"($RES)\"( WITH GRANT OPTION)?;\$/-- &/" "$DIR/roles.sql" > "$TMP/roles.sql"
    n=$(grep -c '^-- GRANT .* ON PARAMETER' "$TMP/roles.sql" || true)
    [ "$n" = 0 ] || echo "parameter grants to the platform's own roles skipped (as the CLI skips their other grants): $n"
    sed -n -E '/^ALTER ROLE /{ s/ SET .*$//; p; }; /^(CREATE ROLE|GRANT) /p' "$TMP/roles.sql" | grep -o '"[^"]*"' | tr -d '"' | sort -u > "$TMP/roles.ref"
    # names of parameters are not roles
    sed -n -E 's/^GRANT .* ON PARAMETER (("[^"]*"(, )?)+) TO .*/\1/p' "$TMP/roles.sql" | grep -o '"[^"]*"' | tr -d '"' | sort -u > "$TMP/params"
    comm -23 "$TMP/roles.ref" "$TMP/params" > "$TMP/roles.ref2"; mv "$TMP/roles.ref2" "$TMP/roles.ref"
    psql "$TARGET_URL" -At -v ON_ERROR_STOP=1 -c 'select rolname from pg_roles' | sort -u > "$TMP/roles.have"
    sed -n -E 's/^CREATE ROLE "([^"]*)".*/\1/p' "$TMP/roles.sql" | sort -u > "$TMP/roles.made"
    sort -u "$TMP/roles.have" "$TMP/roles.made" > "$TMP/roles.known"
    comm -23 "$TMP/roles.ref" "$TMP/roles.known" > "$TMP/roles.missing"
    if [ -s "$TMP/roles.missing" ]; then
      echo "roles the target lacks, created NOLOGIN first: $(tr '\n' ' ' < "$TMP/roles.missing")"
      while read -r r; do echo 'create role :"r" nologin;' | psql "$TARGET_URL" -X -q -v ON_ERROR_STOP=1 -v r="$r" >/dev/null; done < "$TMP/roles.missing"
    fi
    set -- "$@" -f "$TMP/roles.sql"
  fi
  # The auth schema is not in schema.sql: the target's own Auth version creates it. A hosted project can run a newer
  # Auth with columns the target lacks (03/12: classi-staging had 4, e.g. one_time_tokens.link_token_hash; the local
  # image runs Auth v2.197.0). List them by name (schema names, no data). RESTORE_PROOF=1 (the throwaway target of
  # staging-backup.sh) adds them as text so every row loads and is counted; any other target stops here.
  awk '/^COPY "auth"\./ { t = $2; gsub(/"/, "", t); sub(/^auth\./, "", t); s = $0; sub(/^[^(]*\(/, "", s); sub(/\) FROM stdin;$/, "", s);
       n = split(s, c, ", "); for (i = 1; i <= n; i++) { gsub(/"/, "", c[i]); print t "." c[i] } }' "$DIR/data.sql" | sort -u > "$TMP/auth.need"
  psql "$TARGET_URL" -At -v ON_ERROR_STOP=1 -c "select table_name || '.' || column_name from information_schema.columns where table_schema = 'auth'" | sort -u > "$TMP/auth.have"
  comm -23 "$TMP/auth.need" "$TMP/auth.have" > "$TMP/auth.missing"
  if [ -s "$TMP/auth.missing" ]; then
    if [ "${RESTORE_PROOF:-}" != 1 ]; then
      echo "FAIL: the target's Auth is older than the backup's; columns it lacks: $(tr '\n' ' ' < "$TMP/auth.missing")"
      echo "      restore into a project with the same or a newer Auth version"; exit 1
    fi
    echo "auth columns newer than the restore target's Auth, added as text for the proof: $(tr '\n' ' ' < "$TMP/auth.missing")"
    # auth tables belong to supabase_auth_admin in a Supabase stack: as postgres, else through that role (postgres is
    # a member in the local stack), else logged in as it (the local stack gives it the database password)
    OWNER_URL=$(printf '%s' "$TARGET_URL" | sed -E 's#^(postgres(ql)?://)postgres(:|@)#\1supabase_auth_admin\3#')
    while IFS=. read -r t c; do
      q='alter table auth.:"t" add column :"c" text;'
      printf '%s\n' "$q" | psql "$TARGET_URL" -X -q -v ON_ERROR_STOP=1 -v t="$t" -v c="$c" >/dev/null 2>&1 ||
      printf '%s\n' "set role supabase_auth_admin; $q" | psql "$TARGET_URL" -X -q -v ON_ERROR_STOP=1 -v t="$t" -v c="$c" >/dev/null 2>&1 ||
      printf '%s\n' "$q" | psql "$OWNER_URL" -X -q -v ON_ERROR_STOP=1 -v t="$t" -v c="$c" >/dev/null 2>&1 ||
      { echo "FAIL: cannot add auth.$t.$c to the restore target"; exit 1; }
    done < "$TMP/auth.missing"
  fi
  psql "$TARGET_URL" "$@" -f "$DIR/schema.sql" -c 'set session_replication_role = replica' -f "$DIR/data.sql" >/dev/null
fi
# Count the same tables the backup holds.
awk -F'|' '{split($1, a, "."); printf "%sselect %s || chr(124) || count(*) from %s.%s\n", (NR > 1 ? "union all " : ""), "\x27" $1 "\x27", "\"" a[1] "\"", "\"" a[2] "\""}' "$DIR/counts.txt" > "$TMP/q.sql"
psql "$TARGET_URL" -At -v ON_ERROR_STOP=1 -f "$TMP/q.sql" | sort > "$TMP/counts.txt"
if diff -u "$DIR/counts.txt" "$TMP/counts.txt" > "$TMP/diff.txt"; then
  echo "PASS: $(wc -l < "$DIR/counts.txt") tables, every row count matches the backup"
else
  echo "FAIL: row counts differ (table|count):"; grep '^[-+][a-z]' "$TMP/diff.txt"; exit 1
fi
