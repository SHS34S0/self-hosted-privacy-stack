#!/usr/bin/env bash
# Monthly COLD backup: a full encrypted archive of every stack directory.
#
# Install: /usr/local/sbin/vw-monthly.sh, owner root, mode 700
# Schedule (root crontab):  0 4 1 * * /usr/local/sbin/vw-monthly.sh
#
# Because every stack keeps all of its data in bind mounts inside its own
# directory, "archive /home/ops/stacks" == "full backup of everything":
# configs, Vaultwarden data, WireGuard keys, AdGuard settings, TLS state.
# Containers are stopped for the duration so the copy is consistent.
set -euo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

STACKS_DIR="/home/ops/stacks"
BACKUP_DIR="/home/ops/backups/monthly"
PUBKEY="age1REPLACE_WITH_YOUR_PUBLIC_KEY"
KEEP_DAYS=180

VAULT="$STACKS_DIR/vault/docker-compose.yml"
ADGUARD="$STACKS_DIR/adguard/docker-compose.yml"
WGEASY="$STACKS_DIR/wg-easy/docker-compose.yml"

# Always bring the services back up — even if the script fails halfway.
# Order matters: wg-easy creates the "wg" network that AdGuard joins.
start_all() {
  # errexit also applies inside a trap handler: without this, one failing
  # "up" would leave the remaining services stopped.
  set +e
  docker compose -f "$WGEASY" up -d
  docker compose -f "$ADGUARD" up -d
  docker compose -f "$VAULT" up -d
}
trap start_all EXIT

mkdir -p "$BACKUP_DIR"; chown ops:ops "$BACKUP_DIR"

# Reverse order on the way down: AdGuard must leave the "wg" network
# before wg-easy removes it.
docker compose -f "$VAULT" down
docker compose -f "$ADGUARD" down
docker compose -f "$WGEASY" down

# Stream tar straight into age: no unencrypted archive ever touches the disk.
OUT="$BACKUP_DIR/stacks_$(date +%Y%m%d_%H%M%S).tar.age"
tar -C /home/ops -c stacks | age -r "$PUBKEY" -o "$OUT"
chown ops:ops "$OUT"

find "$BACKUP_DIR" -name 'stacks_*.tar.age' -mtime +"$KEEP_DAYS" -delete
