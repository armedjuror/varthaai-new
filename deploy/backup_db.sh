#!/usr/bin/env bash
# Daily backup of the local Varthaai database. Installed by cron — see
# deploy/DB_MIGRATION.md, step 5. Reads the connection from .env.
#
# Set BACKUP_S3_BUCKET (and the settings listed in backup_s3.py) to also copy each
# backup off this server; without it, losing the server loses the backups too.
# BACKUP_S3_PY is a Python that has boto3.
set -euo pipefail
umask 077

APP_DIR="${APP_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PY="${PY:-$APP_DIR/venv/bin/python}"
BACKUP_DIR="${BACKUP_DIR:-$HOME/varthaai-db-backups}"
export KEEP_DAYS="${KEEP_DAYS:-10}"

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

# Rotate before the S3 copy, so an S3 problem can't let files pile up here.
# Old ones go only once today's backup is safely written.
find "$BACKUP_DIR" -maxdepth 1 -name 'varthaai-*.dump' -mtime "+$((KEEP_DAYS - 1))" -delete
echo "$(date -Is) backup ok: $file ($(du -h "$file" | cut -f1))"

if [ -n "${BACKUP_S3_BUCKET:-}" ]; then
  "${BACKUP_S3_PY:-$PY}" "$(dirname "${BASH_SOURCE[0]}")/backup_s3.py" upload "$file"
fi
