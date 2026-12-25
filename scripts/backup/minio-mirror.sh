#!/usr/bin/env bash
# Nightly copy of the uploaded files, from MinIO to the backup bucket, with `mc` (an S3 client that
# talks to both ends, so nothing is staged on disk).
# Runs on the prod host from cron at 03:30 UTC (see install-backup-cron.sh).
#
# Drift guard: refuses to mirror if the number of files drops by more than 5% since the last good
# run, so that an emptied MinIO never reaches the backup.
#
# Exit codes: 1 env file unreadable or a value missing, 2 no `mc` image or MinIO not answering,
# 3 drift guard, 4 the copy failed.
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-flowitup-folio-prod}"
ENV_FILE="${ENV_FILE:-/opt/folio/.env}"
BACKUP_BUCKET="${BACKUP_BUCKET:-${PROJECT_ID}-backups}"
LAST_COUNT_FILE="${LAST_COUNT_FILE:-/var/lib/folio/last-mc-count}"
DROP_THRESHOLD_PCT="${DROP_THRESHOLD_PCT:-95}"  # refuse if SRC < (LAST * 95 / 100)
MINIO_HOST="${MINIO_HOST:-http://127.0.0.1:9000}"
GCS_HOST="${GCS_HOST:-https://storage.googleapis.com}"
# `mc`. MinIO deleted its own images from Docker Hub and Quay in September 2026; this is a maintained
# build of the same tool.
MC_IMAGE="${MC_IMAGE:-cgr.dev/chainguard/minio-client:latest}"

log() { /usr/bin/logger -t minio-mirror -s "$*" 2>&1; }

[[ -r "$ENV_FILE" ]] || { log "ERROR: $ENV_FILE not readable"; exit 1; }

value() { /usr/bin/awk -v k="$1=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$ENV_FILE"; }
S3_ACCESS_KEY=$(value S3_ACCESS_KEY)
S3_SECRET_KEY=$(value S3_SECRET_KEY)
S3_BUCKET=$(value S3_BUCKET)
GCS_HMAC_ACCESS=$(value GCS_HMAC_ACCESS_KEY)
GCS_HMAC_SECRET=$(value GCS_HMAC_SECRET_KEY)

for v in S3_ACCESS_KEY S3_SECRET_KEY S3_BUCKET GCS_HMAC_ACCESS GCS_HMAC_SECRET; do
  [[ -n "${!v}" ]] || { log "ERROR: $v missing from $ENV_FILE"; exit 1; }
done

# `mc` runs in a throwaway container. --network host: MinIO listens on the host's 127.0.0.1 only.
# The keys are exported and passed by name, so that they never show up in `ps`.
export MC_HOST_minio="${MINIO_HOST%%://*}://${S3_ACCESS_KEY}:${S3_SECRET_KEY}@${MINIO_HOST#*://}"
export MC_HOST_gcs="${GCS_HOST%%://*}://${GCS_HMAC_ACCESS}:${GCS_HMAC_SECRET}@${GCS_HOST#*://}"
MC_RUN=(/usr/bin/docker run --rm --network host -e MC_HOST_minio -e MC_HOST_gcs "$MC_IMAGE")

# Fetch the image here rather than inside `docker run`, so that the log says so if it cannot be had.
if ! /usr/bin/docker image inspect "$MC_IMAGE" >/dev/null 2>&1; then
  ERR=$(/usr/bin/docker pull -q "$MC_IMAGE" 2>&1) ||
    { log "ERROR: cannot download $MC_IMAGE: $(tail -n 1 <<<"$ERR" | cut -c 1-300)"; exit 2; }
fi

# How many files there are, for the drift guard below.
if ! SRC_COUNT=$("${MC_RUN[@]}" ls --recursive "minio/${S3_BUCKET}" 2>/dev/null | /usr/bin/wc -l); then
  log "ERROR: cannot list minio/${S3_BUCKET}"
  exit 2
fi

/usr/bin/install -d -m 755 "$(dirname "$LAST_COUNT_FILE")"
LAST_COUNT=$(/usr/bin/cat "$LAST_COUNT_FILE" 2>/dev/null || echo 0)

if [[ "$LAST_COUNT" -gt 0 ]]; then
  THRESHOLD=$(( LAST_COUNT * DROP_THRESHOLD_PCT / 100 ))
  if [[ "$SRC_COUNT" -lt "$THRESHOLD" ]]; then
    log "ABORT: source dropped >$(( 100 - DROP_THRESHOLD_PCT ))% ($LAST_COUNT → $SRC_COUNT, threshold=$THRESHOLD). Refusing to mirror — possible source corruption."
    exit 3
  fi
fi

# Never --remove: a file that disappears from MinIO stays in the backup.
log "mirror start: minio/${S3_BUCKET} → gcs/${BACKUP_BUCKET}/minio-mirror/${S3_BUCKET}/  (src=$SRC_COUNT objects)"
if ! ERR=$("${MC_RUN[@]}" mirror --overwrite --quiet \
  "minio/${S3_BUCKET}" "gcs/${BACKUP_BUCKET}/minio-mirror/${S3_BUCKET}/" 2>&1 >/dev/null); then
  log "ERROR: mirror failed mid-run: $(tail -n 1 <<<"$ERR" | cut -c 1-300)"
  exit 4
fi

# Persist count for next run's drift check.
printf '%s\n' "$SRC_COUNT" > "$LAST_COUNT_FILE"
log "ok: mirrored $SRC_COUNT objects (last=$LAST_COUNT → now=$SRC_COUNT)"
