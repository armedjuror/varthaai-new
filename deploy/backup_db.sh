#!/usr/bin/env bash
# Daily backup of the local Varthaai database. Installed by cron — see
# deploy/DB_MIGRATION.md, step 5. Reads the connection from .env.
#
# Set BACKUP_S3_URI (e.g. s3://my-bucket/varthaai-db) to also copy each backup
# off this server; without it, losing the server loses the backups too.
set -euo pipefail
umask 077

APP_DIR="${APP_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PY="${PY:-$APP_DIR/venv/bin/python}"
BACKUP_DIR="${BACKUP_DIR:-$HOME/varthaai-db-backups}"
KEEP_DAYS="${KEEP_DAYS:-14}"

env_get() {
  "$PY" -c 'import sys; from dotenv import dotenv_values
print(dotenv_values(sys.argv[1]).get(sys.argv[2]) or sys.argv[3])' "$APP_DIR/.env" "$1" "${2:-}"
}

PGHOST="$(env_get DB_HOST 127.0.0.1)"; PGPORT="$(env_get DB_PORT 5432)"
PGDATABASE="$(env_get DB_NAME varthaai_db)"; PGUSER="$(env_get DB_USER varthaai)"
PGPASSWORD="$(env_get DB_PASSWORD)"
export PGHOST PGPORT PGDATABASE PGUSER PGPASSWORD

mkdir -p "$BACKUP_DIR"
file="$BACKUP_DIR/varthaai-$(date +%Y%m%d-%H%M%S).dump"
trap 'rm -f "$file.partial"' EXIT
pg_dump --format=custom --no-owner --no-privileges --file="$file.partial"
pg_restore --list "$file.partial" >/dev/null   # refuse to keep an unreadable archive
mv "$file.partial" "$file"

if [ -n "${BACKUP_S3_URI:-}" ]; then
  aws s3 cp --only-show-errors "$file" "${BACKUP_S3_URI%/}/$(basename "$file")"
fi

# Old ones go only after today's backup succeeded.
find "$BACKUP_DIR" -maxdepth 1 -name 'varthaai-*.dump' -mtime "+$KEEP_DAYS" -delete
echo "$(date -Is) backup ok: $file ($(du -h "$file" | cut -f1))"
