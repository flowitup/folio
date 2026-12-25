#!/usr/bin/env bash
# Daily proof that the backups work: last night's dump exists, restores into an empty Postgres and
# holds users, and last night's copy of the files finished. Only then does it call BACKUP_PING_URL.
# Runs on the prod host from cron at 04:30 UTC (see install-backup-cron.sh).
#
# BACKUP_PING_URL (in the env file, optional) is the address of a "dead man's switch", for example a
# free check at healthchecks.io with a period of 1 day: it e-mails you when the call does NOT come,
# so it also notices a server that is down. Without it, a failure is only a line in the log.
#
# Exit codes: 1 env file unreadable or a value missing, 2 no dump from today, 3 the dump does not
# restore or is empty, 4 the file copy did not finish today.
set -euo pipefail

ENV_FILE="${ENV_FILE:-/opt/folio/.env}"
BACKUP_BUCKET="${BACKUP_BUCKET:-flowitup-folio-prod-backups}"
GCS_HOST="${GCS_HOST:-https://storage.googleapis.com}"
MC_IMAGE="${MC_IMAGE:-cgr.dev/chainguard/minio-client:latest}"

log() { /usr/bin/logger -t backup-verify -s "$*" 2>&1; }
value() { /usr/bin/awk -v k="$1=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$ENV_FILE"; }

[[ -r "$ENV_FILE" ]] || { log "ERROR: $ENV_FILE not readable"; exit 1; }
GCS_KEY=$(value GCS_HMAC_ACCESS_KEY) GCS_SECRET=$(value GCS_HMAC_SECRET_KEY) PING_URL=$(value BACKUP_PING_URL)
[[ -n "$GCS_KEY" && -n "$GCS_SECRET" ]] || { log "ERROR: the GCS_HMAC values are missing from $ENV_FILE"; exit 1; }
export MC_HOST_gcs="${GCS_HOST%%://*}://${GCS_KEY}:${GCS_SECRET}@${GCS_HOST#*://}"
mc() { /usr/bin/docker run --rm -e MC_HOST_gcs "$MC_IMAGE" "$@"; }

TODAY=$(date -u +%F)
KEY="pg-dumps/$TODAY.dump"
mc stat "gcs/$BACKUP_BUCKET/$KEY" >/dev/null 2>&1 || { log "ERROR: no $KEY in the bucket"; exit 2; }

# A throwaway Postgres with no network and no port; --rm also drops its data.
SIDE="folio-restore-test-$$"
trap '/usr/bin/docker rm -f -v "$SIDE" >/dev/null 2>&1 || true' EXIT
/usr/bin/docker run -d --rm --name "$SIDE" --network none --memory 768m \
  -e POSTGRES_PASSWORD=restore-test postgres:16-alpine >/dev/null
for _ in $(seq 60); do
  # Over TCP: during its first start Postgres answers on its socket before it is really up.
  /usr/bin/docker exec "$SIDE" pg_isready -q -h 127.0.0.1 -U postgres && break
  sleep 1
done

if ! ERR=$({ mc cat "gcs/$BACKUP_BUCKET/$KEY" |
  /usr/bin/docker exec -i "$SIDE" pg_restore -U postgres -d postgres --no-owner --no-acl --exit-on-error; } 2>&1); then
  log "ERROR: $KEY does not restore: $(tail -n 1 <<<"$ERR" | cut -c 1-300)"
  exit 3
fi
count() { /usr/bin/docker exec "$SIDE" psql -U postgres -tAc "select count(*) from $1" 2>/dev/null || echo 0; }
USERS=$(count users) INVOICES=$(count invoices)
[[ "$USERS" -gt 0 ]] || { log "ERROR: $KEY restores, but holds no users"; exit 3; }

COPIES=$(/usr/bin/journalctl -t minio-mirror --since "$TODAY 00:00:00 UTC" -o cat --no-pager | grep -c '^ok: ' || true)
if [[ "$COPIES" -eq 0 ]]; then
  log "ERROR: the file copy (minio-mirror) did not finish today"
  exit 4
fi

[[ -z "$PING_URL" ]] || /usr/bin/curl -fsS -m 20 --retry 3 -o /dev/null "$PING_URL" || log "warning: BACKUP_PING_URL did not answer"
log "ok: $KEY restores ($USERS users, $INVOICES expenses) and the files are copied"
