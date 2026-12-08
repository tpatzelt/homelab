#!/bin/bash
# Browse the restic backup read-only, by snapshot date, with any file manager.
#
#   sudo scripts/browse-backup.sh          # mounts at /mnt/restore, Ctrl-C to finish
#
# Then open e.g. /mnt/restore/tags/ar:location:my-data/latest/mnt/storage/data/
# (or snapshots/<date>/...) and copy files out. Nothing can be written to the backup.
#
# Read-only companion to autorestic/autorestic.sh; it does not touch the
# autorestic config. It refuses to run near the weekly backup (Thu 03:00 UTC)
# because that script unmounts /mnt/backup when it finishes.
set -euo pipefail

MOUNT_POINT="/mnt/backup"
DEVICE="/dev/disk/by-label/backup"
ENV_FILE="/home/tim/coding/homelab/secrets/.autorestic.env"
REPO="$MOUNT_POINT/restic-backups"
RESTORE_POINT="/mnt/restore"

[ "$(id -u)" -eq 0 ] || { echo "run with sudo"; exit 1; }

# Thursday 02:30-07:00 UTC belongs to the backup.
dow=$(date -u +%u); hm=$(date -u +%H%M)
if [ "$dow" = 4 ] && [ "$hm" -ge 0230 ] && [ "$hm" -lt 0700 ]; then
    echo "weekly backup window (Thu 02:30-07:00 UTC), try later"; exit 1
fi
# Match process names, not any command line that mentions them (a shell
# waiting on the backup would otherwise count as the backup).
if pgrep -x restic >/dev/null || pgrep -x autorestic >/dev/null ||
   pgrep -f '^(/usr)?(/bin/)?(ba)?sh [^ ]*autorestic\.sh' >/dev/null; then
    echo "a backup/restic job is running, try later"; exit 1
fi

set -a
# shellcheck source=/dev/null
source "$ENV_FILE"
set +a
export RESTIC_REPOSITORY="$REPO"

mounted_here=0
cleanup() {
    mountpoint -q "$RESTORE_POINT" && umount "$RESTORE_POINT" 2>/dev/null || true
    if [ "$mounted_here" = 1 ] && mountpoint -q "$MOUNT_POINT"; then
        umount "$MOUNT_POINT" || umount -l "$MOUNT_POINT"
        echo "backup drive unmounted"
    fi
}
trap cleanup EXIT

if ! mountpoint -q "$MOUNT_POINT"; then
    mount -o ro "$DEVICE" "$MOUNT_POINT"
    mounted_here=1
fi
# A missing repo must never be auto-created (see operations.md, rogue repo 2026-07).
[ -f "$REPO/config" ] || { echo "no restic repo at $REPO"; exit 1; }

mkdir -p "$RESTORE_POINT"
echo "mounting snapshots at $RESTORE_POINT (Ctrl-C to finish)"
echo "  latest personal data: $RESTORE_POINT/tags/ar:location:my-data/latest/mnt/storage/data/"
# --no-lock: the drive is mounted read-only, so restic cannot write a lock file.
restic mount --no-lock --allow-other "$RESTORE_POINT"
