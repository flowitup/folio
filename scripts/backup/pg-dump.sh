#!/usr/bin/env bash
# Nightly Postgres dump, streamed to the backup bucket without touching the host's disk.
# Runs on the prod host from cron at 03:00 UTC (see install-backup-cron.sh).
#
# One object per UTC day. The backup key can add objects but not replace or delete them, so a
# second run on the same day fails (exit 3) instead of overwriting that day's dump.
#
# Exit codes: 1 env file unreadable or a value missing, 2 no running Postgres container,
# 3 no `mc` image, or dump or upload failed.
set -euo pipefail

ENV_FILE="${ENV_FILE:-/opt/folio/.env}"
BACKUP_BUCKET="${BACKUP_BUCKET:-flowitup-folio-prod-backups}"
GCS_HOST="${GCS_HOST:-https://storage.googleapis.com}"
# `mc`, the S3 client. MinIO deleted its own images from Docker Hub and Quay in September 2026;
# this is a maintained build of the same tool.
MC_IMAGE="${MC_IMAGE:-cgr.dev/chainguard/minio-client:latest}"

log() { /usr/bin/logger -t pg-dump -s "$*" 2>&1; }
value() { /usr/bin/awk -v k="$1=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$ENV_FILE"; }

[[ -r "$ENV_FILE" ]] || { log "ERROR: $ENV_FILE not readable"; exit 1; }
DB_USER=$(value POSTGRES_USER) DB_NAME=$(value POSTGRES_DB)
GCS_KEY=$(value GCS_HMAC_ACCESS_KEY) GCS_SECRET=$(value GCS_HMAC_SECRET_KEY)
for v in DB_USER DB_NAME GCS_KEY GCS_SECRET; do
  [[ -n "${!v}" ]] || { log "ERROR: the value for $v is missing from $ENV_FILE"; exit 1; }
done
# Exported and passed by name, so that the key never shows up in `ps`.
export MC_HOST_gcs="${GCS_HOST%%://*}://${GCS_KEY}:${GCS_SECRET}@${GCS_HOST#*://}"

# By image, because compose names the container `<project>-db-1`.
PG=$(/usr/bin/docker ps --filter ancestor=postgres:16-alpine --filter name=db --format '{{.Names}}' | head -n 1)
[[ -n "$PG" ]] || { log "ERROR: no Postgres container running"; exit 2; }

# Fetch the image here rather than inside `docker run`, so that the log says so if it cannot be had.
if ! /usr/bin/docker image inspect "$MC_IMAGE" >/dev/null 2>&1; then
  ERR=$(/usr/bin/docker pull -q "$MC_IMAGE" 2>&1) ||
    { log "ERROR: cannot download $MC_IMAGE: $(tail -n 1 <<<"$ERR" | cut -c 1-300)"; exit 3; }
fi

KEY="pg-dumps/$(date -u +%F).dump"
log "starting: $DB_NAME from $PG to gs://$BACKUP_BUCKET/$KEY"
if ! ERR=$({ /usr/bin/docker exec "$PG" pg_dump -U "$DB_USER" -d "$DB_NAME" -Fc |
  /usr/bin/docker run --rm -i -e MC_HOST_gcs "$MC_IMAGE" pipe "gcs/$BACKUP_BUCKET/$KEY" >/dev/null; } 2>&1); then
  log "ERROR: dump or upload failed: $(tail -n 1 <<<"$ERR" | cut -c 1-300)"
  exit 3
fi
log "ok: uploaded $KEY"
