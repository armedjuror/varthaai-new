# Moving the database from Neon to this server

The app already reads its database from `DB_*` in `.env`, so nothing in the code
changes. `deploy/migrate_neon_to_local.sh` copies the data, checks it, and
switches `.env`. Neon is only read, never changed.

Why: Neon's free plan gives 100 CU-hours a month and sleeps only after 5 idle
minutes. Celery's `poll-open-prs` task queries the database every 5 minutes
(`DEBUGGER_PR_POLL_SECONDS`), which can keep it awake all month: about
180 CU-hours at the smallest size.

## 1. Unlock Neon
While the quota is exceeded Neon refuses every connection, `pg_dump` included.
Upgrade the project to Launch (pay per use, no monthly minimum), or wait for the
next billing period.

## 2. PostgreSQL on this server
The local version must be the same as Neon's or newer. Neon's version is shown in
its console under the project's settings.
```bash
pg_lsclusters                 # already installed? which version and port?
```
If it is missing or older, install the matching version from the PostgreSQL
project's own repository (replace 17 with Neon's version):
```bash
sudo apt install -y postgresql-common
sudo /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh
sudo apt install -y postgresql-17
pg_lsclusters
```
If the server already runs an older PostgreSQL for another app, the new version
is installed beside it on another port, usually 5433. Put `LOCAL_PORT=5433` in
front of the commands below.

PostgreSQL listens only on localhost by default. Keep it that way, and do not
open 5432 in the EC2 security group.

## 3. Check, then move
```bash
cd /home/ubuntu/varthaai-new
./deploy/migrate_neon_to_local.sh check    # changes nothing
./deploy/migrate_neon_to_local.sh run
```
`run` stops `varthaai`, `varthaai-celery` and `varthaai-mcp`, copies the database,
compares the row count and ID counter of every table, switches `.env`, and starts
the services again. The site is down while it runs. If a step fails before the
switch, `.env` stays on Neon and the services are started again.

## 4. Confirm
- Storefront loads, admin login works, and the newest orders are there.
- Place a test order.
- `journalctl -u varthaai -u varthaai-celery -u varthaai-mcp --since '10 min ago'`

To go back: `./deploy/migrate_neon_to_local.sh rollback`. Orders taken after the
move are not copied back to Neon.

The dump and the old `.env` stay in `~/varthaai-db-migration`. Both hold private
data: delete them, and the Neon project, once the new setup has run well for a
couple of weeks.

## 5. Daily backup
Neon kept restore history. This server does not, so set this up the same day:
```bash
./deploy/backup_db.sh         # try it once
crontab -e
```
```
30 3 * * * /home/ubuntu/varthaai-new/deploy/backup_db.sh >> /home/ubuntu/varthaai-db-backups/backup.log 2>&1
```
It keeps 14 days in `~/varthaai-db-backups`. Those are lost if the server is lost,
so also set `BACKUP_S3_URI=s3://bucket/path` at the top of the crontab (needs the
AWS CLI and permission to write to that bucket).

Restore a backup into a fresh database and look at it:
```bash
sudo -u postgres createdb -O varthaai varthaai_restore
pg_restore -h 127.0.0.1 -U varthaai -d varthaai_restore --no-owner <file>.dump
```
