#!/usr/bin/env bash
# Daily HOT backup of the Vaultwarden database — no downtime.
#
# Install: /usr/local/sbin/vw-backup.sh, owner root, mode 700
# Schedule (root crontab):  30 3 * * * /usr/local/sbin/vw-backup.sh
#
# 1. Vaultwarden makes a consistent SQLite snapshot of the live database.
# 2. The snapshot is encrypted with the age PUBLIC key (the server cannot
#    decrypt its own backups — the private key never leaves the admin).
# 3. The plaintext snapshot is removed; encrypted copies older than
#    KEEP_DAYS are rotated out. Off-site machines pull the .age files.
set -euo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

DATA_DIR="/home/ops/stacks/vault/vw-data"
BACKUP_DIR="/home/ops/backups"
# Public key from `age-keygen` — safe to keep on the server (encrypt only).
PUBKEY="age1REPLACE_WITH_YOUR_PUBLIC_KEY"
KEEP_DAYS=14

mkdir -p "$BACKUP_DIR"; chown ops:ops "$BACKUP_DIR"

# Built-in online backup (Vaultwarden 1.32.1+): writes db_YYYYMMDD_HHMMSS.sqlite3
docker exec vaultwarden /vaultwarden backup
SNAP="$(ls -1t "$DATA_DIR"/db_*.sqlite3 | head -n1)"

OUT="$BACKUP_DIR/vw_$(date +%Y%m%d_%H%M%S).sqlite3.age"
age -r "$PUBKEY" -o "$OUT" "$SNAP"
rm -f "$SNAP"
chown ops:ops "$OUT"

find "$BACKUP_DIR" -name 'vw_*.sqlite3.age' -mtime +"$KEEP_DAYS" -delete
