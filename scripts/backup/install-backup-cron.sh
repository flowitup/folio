#!/usr/bin/env bash
# Installs Folio's nightly jobs on the prod host: copies the scripts next to it to /usr/local/bin and
# writes /etc/cron.d/folio-backups. Run it as root on the host, from a copy of this folder. Nothing in
# this folder is synced by a deploy.
#
#   ./install-backup-cron.sh                                   the backups and their daily check
#   ./install-backup-cron.sh --with-reminders --with-purge     the same, plus the jobs named
#
#   --with-reminders   push reminders to users' phones (send-reminders.sh)
#   --with-purge       erase for good what users deleted more than 30 days ago (purge-deleted-files.sh)
#
# The cron file holds exactly what the last run asked for: leave an option out to stop that job.
# Every script logs through `logger`: journalctl -t pg-dump -t minio-mirror -t backup-verify
#
# Exit codes: 1 not run as root, 2 unknown option or a script missing (nothing is installed then).
set -euo pipefail

SRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BIN_DIR="${BIN_DIR:-/usr/local/bin}"
CRON_FILE="${CRON_FILE:-/etc/cron.d/folio-backups}"

[[ $EUID -eq 0 ]] || { echo "ERROR: run as root" >&2; exit 1; }

SCRIPTS=(pg-dump.sh minio-mirror.sh verify-latest-dump.sh)
# The host's clock is UTC.
CRON="# Folio nightly jobs (UTC). Written by scripts/backup/install-backup-cron.sh: change it there.
0 3 * * * root $BIN_DIR/pg-dump.sh >/dev/null 2>&1
30 3 * * * root $BIN_DIR/minio-mirror.sh >/dev/null 2>&1
30 4 * * * root $BIN_DIR/verify-latest-dump.sh >/dev/null 2>&1"

for option in "$@"; do
  case "$option" in
    --with-purge)
      # Before the 03:30 copy, so that what it erases is not copied again.
      SCRIPTS+=(purge-deleted-files.sh)
      CRON+=$'\n'"30 2 * * * root $BIN_DIR/purge-deleted-files.sh 2>&1 | /usr/bin/logger -t purge-deleted-files" ;;
    --with-reminders)
      # The job reads the Paris clock itself and never sends the same reminder twice.
      SCRIPTS+=(send-reminders.sh)
      CRON+=$'\n'"*/15 * * * * root $BIN_DIR/send-reminders.sh 2>&1 | /usr/bin/logger -t send-reminders" ;;
    *) echo "ERROR: unknown option $option" >&2; exit 2 ;;
  esac
done

# Check all of them before installing any.
for s in "${SCRIPTS[@]}"; do
  [[ -f "$SRC_DIR/$s" ]] || { echo "ERROR: $SRC_DIR/$s is missing" >&2; exit 2; }
done
for s in "${SCRIPTS[@]}"; do install -m 755 "$SRC_DIR/$s" "$BIN_DIR/$s"; done
if [[ -f "$CRON_FILE" ]]; then cp -p "$CRON_FILE" "/root/$(basename "$CRON_FILE").$(date -u +%Y%m%dT%H%M%SZ)"; fi
printf '%s\n' "$CRON" >"$CRON_FILE"
chmod 644 "$CRON_FILE"

echo "Installed in $CRON_FILE:"
grep -v '^#' "$CRON_FILE"
echo
echo "Check it now: $BIN_DIR/pg-dump.sh && $BIN_DIR/minio-mirror.sh && $BIN_DIR/verify-latest-dump.sh"
echo "(pg-dump.sh fails if today's dump already exists: that is expected.)"
