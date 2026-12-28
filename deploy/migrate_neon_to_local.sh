#!/usr/bin/env bash
# Move the Varthaai database from Neon to PostgreSQL on this server.
# Full walkthrough: deploy/DB_MIGRATION.md
#
#   ./deploy/migrate_neon_to_local.sh check     # read-only: is everything ready?
#   ./deploy/migrate_neon_to_local.sh run       # dump, restore, verify, switch .env
#   ./deploy/migrate_neon_to_local.sh rollback  # point .env back at Neon
#
# Run as the app user (ubuntu), with sudo available. Neon is only ever read.
# The app is stopped during `run` so no order can land in Neon after the dump.
# .env is changed only after every table's row count matches; if anything fails
# before that, .env is left alone and the services are started again.
set -euo pipefail
umask 077

APP_DIR="${APP_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
ENV_FILE="$APP_DIR/.env"
PY="${PY:-$APP_DIR/venv/bin/python}"
WORK_DIR="${WORK_DIR:-$HOME/varthaai-db-migration}"
SERVICES="${SERVICES-varthaai varthaai-celery varthaai-mcp}"
LOCAL_HOST=127.0.0.1
LOCAL_PORT="${LOCAL_PORT:-5432}"
LOCAL_DB="${LOCAL_DB:-varthaai_db}"
LOCAL_USER="${LOCAL_USER:-varthaai}"
LOCAL_RO_USER="${LOCAL_RO_USER:-varthaai_ro}"

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

# Read one value exactly as settings.py does (python-dotenv, no shell expansion).
env_get() {
  "$PY" -c 'import sys; from dotenv import dotenv_values
print(dotenv_values(sys.argv[1]).get(sys.argv[2]) or sys.argv[3])' "$ENV_FILE" "$1" "${2:-}"
}

src() {  # run a client program against Neon
  PGHOST="$SRC_HOST" PGPORT="$SRC_PORT" PGDATABASE="$SRC_DB" PGUSER="$SRC_USER" \
  PGPASSWORD="$SRC_PASS" PGSSLMODE="${SRC_SSLMODE:-require}" PGCONNECT_TIMEOUT=20 "$@"
}
dst() {  # run a client program against the new local database, as the app user
  PGHOST="$LOCAL_HOST" PGPORT="$LOCAL_PORT" PGDATABASE="$LOCAL_DB" PGUSER="$LOCAL_USER" \
  PGPASSWORD="$NEW_PASS" PGCONNECT_TIMEOUT=10 "$@"
}
admin() { (cd / && sudo -u postgres psql -p "$LOCAL_PORT" -X -v ON_ERROR_STOP=1 "$@"); }

installed_services() {
  local s
  for s in $SERVICES; do
    if systemctl cat "$s" >/dev/null 2>&1; then echo "$s"; fi
  done
}
stop_services()  { local s; for s in $(installed_services); do sudo systemctl stop "$s"; done; }
start_services() { local s; for s in $(installed_services); do sudo systemctl start "$s"; done; }

preflight() {
  [ "$(id -u)" -ne 0 ] || [ -n "${ALLOW_ROOT:-}" ] || die "Run as the app user (ubuntu), not root."
  [ -f "$ENV_FILE" ] || die "No .env at $ENV_FILE"
  [ -x "$PY" ] || die "No virtualenv Python at $PY"
  local c
  for c in psql pg_dump pg_restore openssl; do
    command -v "$c" >/dev/null || die "$c is not installed (see deploy/DB_MIGRATION.md, step 2)."
  done

  SRC_HOST="$(env_get DB_HOST 127.0.0.1)"; SRC_PORT="$(env_get DB_PORT 5432)"
  SRC_DB="$(env_get DB_NAME varthaai_db)"; SRC_USER="$(env_get DB_USER varthaai)"
  SRC_PASS="$(env_get DB_PASSWORD)"
  # pg_dump needs a direct connection, not Neon's transaction pooler.
  SRC_HOST="${SRC_HOST/-pooler./.}"
  case "$SRC_HOST" in
    *.neon.tech) ;;
    *) [ -n "${ALLOW_ANY_SOURCE:-}" ] || die ".env DB_HOST is '$SRC_HOST', not Neon. Already migrated?" ;;
  esac

  say "Connecting to Neon"
  local src_num dst_num dump_major size_kb free_kb
  src_num="$(src psql -XAtc 'SHOW server_version_num')" || die \
"Neon refused the connection. If it says the quota is exceeded, upgrade the plan
or wait for the monthly reset, then run this again. Nothing was changed."
  say "Connecting to local PostgreSQL on port $LOCAL_PORT"
  dst_num="$(admin -d postgres -Atc 'SHOW server_version_num')" || die \
    "Local PostgreSQL is not reachable (see deploy/DB_MIGRATION.md, step 2)."

  SRC_MAJOR=$((src_num / 10000)); DST_MAJOR=$((dst_num / 10000))
  # With several PostgreSQL versions installed, the plain commands can resolve to
  # an older one, so use the local server's own version.
  if [ -x "/usr/lib/postgresql/$DST_MAJOR/bin/pg_dump" ]; then
    PATH="/usr/lib/postgresql/$DST_MAJOR/bin:$PATH"
  fi
  dump_major="$(pg_dump --version | sed -E 's/.* ([0-9]+).*/\1/;q')"
  echo "Neon: PostgreSQL $SRC_MAJOR | local: PostgreSQL $DST_MAJOR | pg_dump: $dump_major"
  [ "$DST_MAJOR" -ge "$SRC_MAJOR" ] || die \
    "Local PostgreSQL ($DST_MAJOR) is older than Neon ($SRC_MAJOR). Install $SRC_MAJOR (DB_MIGRATION.md, step 2)."
  [ "$dump_major" -ge "$SRC_MAJOR" ] || die "pg_dump ($dump_major) is older than Neon ($SRC_MAJOR)."

  size_kb="$(src psql -XAtc 'SELECT pg_database_size(current_database())/1024')"
  mkdir -p "$WORK_DIR"
  free_kb="$(df -Pk "$WORK_DIR" | awk 'NR==2{print $4}')"
  echo "Database: $((size_kb / 1024)) MB | free disk: $((free_kb / 1024)) MB"
  [ "$free_kb" -gt $((size_kb * 3 + 1048576)) ] || die "Not enough free disk (want 3x the database + 1 GB)."

  echo "Extensions on Neon: $(src psql -XAtc "SELECT coalesce(string_agg(extname, ', '), 'none') FROM pg_extension WHERE extname <> 'plpgsql'")"
  echo "Schemas on Neon: $(src psql -XAtc "SELECT string_agg(nspname, ', ') FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'")"

  (cd "$APP_DIR" && "$PY" manage.py migrate --check >/dev/null) || die \
"The code on this server has migrations that Neon does not. Run
'$PY manage.py migrate' first, so both copies start out the same."

  local existing
  existing="$(admin -d postgres -Atc "SELECT string_agg(rolname, ', ') FROM pg_roles WHERE rolname IN ('$LOCAL_USER', '$LOCAL_RO_USER')")"
  [ -z "$existing" ] || echo "NOTE: local user(s) $existing already exist; 'run' gives them new passwords. Stop here if another app logs in with them."

  if [ "$(admin -d postgres -Atc "SELECT 1 FROM pg_database WHERE datname='$LOCAL_DB'")" = 1 ]; then
    local n
    n="$(admin -d "$LOCAL_DB" -Atc "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE c.relkind IN ('r','p') AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'")"
    [ "$n" = 0 ] || die \
"Local database '$LOCAL_DB' already exists and has $n tables. This script never
overwrites one. Rename it first if it is an old copy:
  sudo -u postgres psql -c 'ALTER DATABASE $LOCAL_DB RENAME TO ${LOCAL_DB}_old'"
  fi
}

# "schema.table<TAB>rows" for every table, then "sequence<TAB>last value".
snapshot() {
  "$1" psql -XAt -F $'\t' -v ON_ERROR_STOP=1 <<'SQL'
SELECT format('SELECT %L, count(*) FROM %I.%I', schemaname||'.'||tablename, schemaname, tablename)
FROM pg_tables WHERE schemaname !~ '^pg_' AND schemaname <> 'information_schema'
ORDER BY schemaname, tablename \gexec
SELECT format('SELECT %L, last_value, is_called FROM %I.%I', 'seq '||schemaname||'.'||sequencename, schemaname, sequencename)
FROM pg_sequences ORDER BY schemaname, sequencename \gexec
SQL
}

# Update keys in .env in place, keeping comments and every other line.
env_switch() {
  NEW_PASS="$NEW_PASS" NEW_RO_PASS="$NEW_RO_PASS" "$PY" - "$ENV_FILE" \
    "$LOCAL_HOST" "$LOCAL_PORT" "$LOCAL_DB" "$LOCAL_USER" "$LOCAL_RO_USER" <<'PY'
import os, re, sys
path, host, port, db, user, ro = sys.argv[1:]
new = {
    'DB_HOST': host, 'DB_PORT': port, 'DB_NAME': db, 'DB_USER': user,
    'DB_PASSWORD': os.environ['NEW_PASS'],
    'DB_RO_HOST': host, 'DB_RO_PORT': port, 'DB_RO_NAME': db, 'DB_RO_USER': ro,
    'DB_RO_PASSWORD': os.environ['NEW_RO_PASS'],
}
out, seen = [], set()
for line in open(path, encoding='utf-8').read().splitlines():
    m = re.match(r'\s*(?:export\s+)?([A-Z_]+)\s*=', line)
    if m and m.group(1) in new:
        if m.group(1) in seen:
            continue
        seen.add(m.group(1))
        line = f'{m.group(1)}={new[m.group(1)]}'
    out.append(line)
out += [f'{k}={v}' for k, v in new.items() if k not in seen]
# Write in place so the file keeps its owner and permissions.
with open(path, 'w', encoding='utf-8') as fh:
    fh.write('\n'.join(out) + '\n')
PY
}

SWITCHED=0
on_exit() {
  local code=$?
  if [ "$code" -ne 0 ] && [ "$SWITCHED" -eq 0 ]; then
    printf '\nStopped before switching. .env still points at Neon; starting the services again.\n' >&2
    start_services || true
  fi
}

run() {
  preflight
  local stamp dump role
  stamp="$(date +%Y%m%d-%H%M%S)"
  dump="$WORK_DIR/neon-$stamp.dump"
  NEW_PASS="$(openssl rand -hex 24)"; NEW_RO_PASS="$(openssl rand -hex 24)"

  trap on_exit EXIT
  say "Stopping the app so nothing is written during the copy"
  stop_services

  say "Copying the data out of Neon to $dump"
  snapshot src > "$WORK_DIR/neon-$stamp.counts"
  src pg_dump --format=custom --no-owner --no-privileges --file="$dump"
  pg_restore --list "$dump" >/dev/null

  say "Creating the local database and its two users"
  for role in "$LOCAL_USER:$NEW_PASS" "$LOCAL_RO_USER:$NEW_RO_PASS"; do
    admin -d postgres -q <<SQL
SELECT 'CREATE ROLE "${role%%:*}"' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='${role%%:*}') \gexec
ALTER ROLE "${role%%:*}" LOGIN PASSWORD '${role#*:}';
SQL
  done
  admin -d postgres -q <<SQL
SELECT 'CREATE DATABASE "$LOCAL_DB" OWNER "$LOCAL_USER" TEMPLATE template0 ENCODING ''UTF8'''
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname='$LOCAL_DB') \gexec
ALTER DATABASE "$LOCAL_DB" OWNER TO "$LOCAL_USER";
SQL
  admin -d "$LOCAL_DB" -qc "ALTER SCHEMA public OWNER TO \"$LOCAL_USER\""

  say "Restoring"
  # The archive's own "CREATE SCHEMA public" would clash with the existing one.
  pg_restore --list "$dump" | grep -vE ' SCHEMA - public | COMMENT - SCHEMA public ' > "$WORK_DIR/restore-$stamp.list"
  dst pg_restore --no-owner --no-privileges --exit-on-error --single-transaction \
    --use-list="$WORK_DIR/restore-$stamp.list" --dbname="$LOCAL_DB" "$dump"
  admin -d "$LOCAL_DB" -qc 'ANALYZE'

  # FOR ROLE matters: later migrations run as the app user, and default
  # privileges only cover tables created by the role they are set for.
  admin -d "$LOCAL_DB" -q <<SQL
GRANT CONNECT ON DATABASE "$LOCAL_DB" TO "$LOCAL_RO_USER";
GRANT USAGE ON SCHEMA public TO "$LOCAL_RO_USER";
GRANT SELECT ON ALL TABLES IN SCHEMA public TO "$LOCAL_RO_USER";
ALTER DEFAULT PRIVILEGES FOR ROLE "$LOCAL_USER" IN SCHEMA public GRANT SELECT ON TABLES TO "$LOCAL_RO_USER";
SQL

  say "Comparing row counts and ID counters, table by table"
  snapshot dst > "$WORK_DIR/local-$stamp.counts"
  [ -s "$WORK_DIR/neon-$stamp.counts" ] || die "Neon returned no tables."
  diff "$WORK_DIR/neon-$stamp.counts" "$WORK_DIR/local-$stamp.counts" || die "The copies differ (Neon <, local >)."
  echo "All $(grep -vc '^seq ' "$WORK_DIR/local-$stamp.counts") tables match."

  say "Switching .env to the local database"
  cp -p "$ENV_FILE" "$WORK_DIR/env.before-migration"
  SWITCHED=1
  env_switch
  if ! (cd "$APP_DIR" && "$PY" manage.py check --database default --database readonly \
        && "$PY" manage.py migrate --check); then
    cp "$WORK_DIR/env.before-migration" "$ENV_FILE"; SWITCHED=0
    die "Django could not use the local database, so .env was put back."
  fi
  start_services

  say "Done. The app is running on the local database."
  echo "Rollback:   $0 rollback"
  echo "Next:       set up the daily backup (deploy/DB_MIGRATION.md, step 5)."
}

rollback() {
  [ -f "$WORK_DIR/env.before-migration" ] || die "No saved .env in $WORK_DIR"
  cat <<MSG
This points the app back at Neon. Orders and payments taken since the move stay
in the local database and will NOT be in Neon.
MSG
  read -rp "Type 'rollback' to continue: " answer
  [ "$answer" = rollback ] || die "Cancelled."
  stop_services
  cp -p "$ENV_FILE" "$WORK_DIR/env.local-db"
  cp "$WORK_DIR/env.before-migration" "$ENV_FILE"
  start_services
  say "Back on Neon. The local settings are saved in $WORK_DIR/env.local-db"
}

case "${1:-}" in
  check) preflight; say "Ready. Nothing was changed." ;;
  run) run ;;
  rollback) rollback ;;
  *) sed -n '2,13p' "$0"; exit 1 ;;
esac
