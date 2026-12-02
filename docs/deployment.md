# Deployment Guide

A chronological walkthrough from a clean server to a fully working system. The order of steps is exactly how it should be done on a fresh server.

Placeholders used below:

- `203.0.113.10` — the VPS public IP
- `vault.example.com` — the domain for the password manager
- `10.42.42.0/24` — the internal Docker network for VPN and DNS
- `10.8.0.0/24` — the WireGuard client subnet
- `ops` — the unprivileged admin user

Ready-to-use files for each step live in [`examples/`](../examples/).

## Overview

1. Rent a VPS (Vultr)
2. Domain and DNS record (Cloudflare)
3. Base server setup
4. Admin user `ops` instead of root
5. SSH hardening: keys only, no root login
6. Firewall (two levels: Vultr + system)
7. Docker
8. Stack layout: self-contained stacks in `/home/ops/stacks`
9. Password manager (Vaultwarden + Caddy + HTTPS)
10. VPN (wg-easy / WireGuard)
11. Ad blocker (AdGuard Home) + VPN wiring
12. Home server (NUC) + Immich
13. Backups: encrypted, 3-2-1, pull model
14. Updates

---

## 1. Rent a VPS

Create a server (instance) in the Vultr panel. Choose a plan with a public IPv4 address and enough memory for lightweight services (the password manager, VPN, and DNS use little). Operating system: Ubuntu (LTS).

After creation, Vultr shows the server's public IP — referred to below as `203.0.113.10`.

![Vultr instance overview](images/vultr-instance.png)

---

## 2. Domain and DNS (Cloudflare)

The password manager needs a domain, because the Bitwarden apps require HTTPS and the certificate is issued to a domain name.

In Cloudflare, create a DNS record for `example.com`:

- Type: **A**
- Name: `vault`
- Address: `203.0.113.10`
- Proxy status: **grey cloud (DNS only)**, NOT orange. With the orange cloud, TLS would terminate on Cloudflare's servers (so they would see the vault traffic), and certificate issuance on the server would fail.

This creates `vault.example.com` pointing to the VPS. Verify (should return the server IP):

```shell
dig +short vault.example.com
```

![Cloudflare DNS record (DNS only)](images/cloudflare-dns.png)

---

## 3. Base server setup

The very first login is as `root` (the only account on a fresh server). This is the only step done as root — from step 4 on, everything is done as `ops`.

Swap — a memory reserve for spikes (important on a small server):

```shell
fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab
echo 'vm.swappiness=10' > /etc/sysctl.d/99-swappiness.conf && sysctl -p /etc/sysctl.d/99-swappiness.conf
```

Automatic security updates — so critical patches install themselves:

```shell
apt update && apt install -y unattended-upgrades
echo 'unattended-upgrades unattended-upgrades/enable_auto_updates boolean true' | debconf-set-selections
DEBIAN_FRONTEND=noninteractive dpkg-reconfigure -f noninteractive unattended-upgrades
```

Tools used later for backups:

```shell
apt install -y age rsync
```

---

## 4. Admin user `ops` instead of root

Working as root means every typo and every compromised process has full control of the server. Instead, create an ordinary user who raises privileges with `sudo` only when needed.

1. Generate an SSH key on your local machine (if you do not have one):

```shell
ssh-keygen -t ed25519
```

2. Copy it to the server (still as root at this point):

```shell
ssh-copy-id root@203.0.113.10
```

3. Create the user and give it `sudo`:

```shell
adduser ops
usermod -aG sudo ops
```

4. Copy the SSH key to `ops`, with the right ownership:

```shell
rsync --archive --chown=ops:ops ~/.ssh /home/ops
```

5. In a **new** terminal, check that key login and sudo work — keep the root session open until this succeeds:

```shell
ssh ops@203.0.113.10
sudo -v
```

**Do not add `ops` to the `docker` group.** Membership in that group is equivalent to root without a password (`docker run -v /:/host …` mounts the whole host). `ops` runs Docker through `sudo` — so a stolen SSH key alone is not enough; the sudo password is needed too.

---

## 5. SSH hardening

Goal: no password login at all (bots cannot brute-force a key), no direct root login, and only `ops` may log in.

Create a separate drop-in file instead of editing the main `sshd_config` — see [`examples/ssh/00-hardening.conf`](../examples/ssh/00-hardening.conf):

```shell
sudo tee /etc/ssh/sshd_config.d/00-hardening.conf >/dev/null <<'EOF'
PermitRootLogin no
PasswordAuthentication no
AllowUsers ops
EOF
sudo sshd -t && sudo systemctl restart ssh
```

Why the `00-` prefix matters: the main `sshd_config` contains `Include /etc/ssh/sshd_config.d/*.conf`, the files are read in alphabetical order, and for most directives **the first value wins**. cloud-init installs `50-cloud-init.conf`, which may turn password login back on. `00-hardening.conf` is read before `50-…`, so its values take priority.

Check the effective settings, then test from a third terminal: `ssh ops@…` must work, `ssh root@…` must be refused.

```shell
sudo sshd -T | grep -Ei '^(permitrootlogin|passwordauthentication|allowusers)'
ssh root@203.0.113.10        # must be refused
```

Fallback access if the key is ever lost: the web console in the Vultr panel works independently of SSH (log in as `ops` with its password).

---

## 6. Firewall (two levels)

On Vultr the firewall operates on two levels, and both must be configured.

### Level 1: system firewall (ufw) on the server itself

```shell
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow OpenSSH
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw allow 51820/udp
sudo ufw --force enable
```

This blocks all incoming traffic except the needed ports: SSH (22), HTTP/HTTPS (80/443) for the password manager, and 51820 for the VPN.

### Level 2: Vultr cloud firewall

In the Vultr panel, create a Firewall Group and attach it to the server, allowing the same ports. This level sits in front of the server — traffic is filtered before it even reaches ufw. The wg-easy panel port `51821` is **not** allowed.

Why both levels: when Docker publishes ports, it writes its own rules that bypass ufw. So a service port can become reachable from outside even if ufw is set to block it. The Vultr cloud firewall is an independent barrier that guards against this.

![Vultr Firewall Group rules](images/vultr-firewall.png)

---

## 7. Docker

All services run in containers. Install Docker with the official script:

```shell
curl -fsSL https://get.docker.com | sudo sh
```

---

## 8. Stack layout

Every service is a self-contained "stack" in its own directory under the `ops` home:

```
/home/ops/stacks/
├── vault/      # Caddy + Vaultwarden
├── wg-easy/    # WireGuard VPN hub
└── adguard/    # AdGuard Home
```

The rule: **all data lives inside the stack directory as bind mounts (`./something`)**, never in named Docker volumes under `/var/lib/docker/volumes`. Then a full backup of a stack is simply an archive of its directory, and moving a stack to another server is copying one folder.

Why not named volumes: Compose names the project after its directory and names volumes `<project>_<volume>`. Rename the directory and Compose silently creates new, empty volumes — for wg-easy that means a VPN with no clients. Where a project name must stay stable regardless of the folder name, pin it with `name:` at the top of the compose file (the vault stack does this: `name: stack-vault`).

```shell
mkdir -p /home/ops/stacks/vault /home/ops/stacks/wg-easy /home/ops/stacks/adguard
```

All `docker compose` commands below are run with `sudo` from the stack directory.

---

## 9. Password manager (Vaultwarden + Caddy)

Vaultwarden runs behind the Caddy reverse proxy, which automatically obtains a TLS certificate for the domain.

```shell
cd /home/ops/stacks/vault
```

Generate the admin-panel token (prompts for a password, outputs an `$argon2id$...` hash string):

```shell
sudo docker run --rm -it vaultwarden/server /vaultwarden hash
```

Copy the compose file, `Caddyfile`, and `.env.example` from [`examples/vaultwarden/`](../examples/vaultwarden/) into this directory. Rename `.env.example` to `.env`, paste your generated hash into it, and restrict it: `chmod 600 .env`. Set your real domain in `Caddyfile` and in the compose file.

Key points of the compose file:

- `name: stack-vault` pins the project name;
- `./caddy_data`, `./caddy_config`, `./vw-data` — all data inside the stack directory;
- `SIGNUPS_ALLOWED: "false"` — strangers cannot register accounts.

Start it:

```shell
sudo docker compose up -d
sudo docker compose logs caddy | grep -i certificate
```

Success is the line `certificate obtained successfully`. After that, `https://vault.example.com` opens with a green padlock.

Creating accounts: registration is closed by default. To add yourself or a family member, temporarily set `SIGNUPS_ALLOWED: "true"` (or send an invitation from `https://vault.example.com/admin`), register, then set it back to `"false"`. Apply every change with `sudo docker compose up -d` — `docker compose restart` does **not** re-read environment variables.

The vault master password is the most important one — store it safely and separately (on paper). In the Bitwarden app, set the Server URL to `https://vault.example.com`.

![Vaultwarden login with a valid Let's Encrypt certificate](images/vaultwarden-login-https.png)

![Bitwarden desktop app connected to the self-hosted server](images/vaultwarden-bitwarden-app.png)

---

## 10. VPN (wg-easy / WireGuard)

```shell
cd /home/ops/stacks/wg-easy
```

Copy the compose file from [`examples/wg-easy/`](../examples/wg-easy/). Key points:

- image version `15` (`:latest` still points to the old v14);
- `./etc_wireguard` — server keys and client configs live inside the stack directory;
- a dedicated `wg` network with a fixed name and subnet `10.42.42.0/24` (AdGuard joins it later);
- `INSECURE=true` — the panel is served over plain HTTP; acceptable only because it is never exposed publicly (see below);
- the capabilities WireGuard needs for network management.

Start it (wg-easy must always start **before** AdGuard):

```shell
sudo docker compose up -d
```

Initial setup is done through the web panel on port 51821 — **not over the public internet**. Port 51821 is closed in the Vultr firewall, so reach it through an SSH tunnel from your machine:

```shell
ssh -L 51821:127.0.0.1:51821 ops@203.0.113.10
```

and open `http://localhost:51821`. In the wizard, set the host (the public IP `203.0.113.10`), the port (`51820`), and a username and password for the panel. Then create clients (one per device) and transfer the configs to the devices (on a phone, by scanning a QR code in the WireGuard app). From then on the panel is reached over the VPN at `http://10.8.0.1:51821`. Enable two-factor authentication for the panel.

Per-client firewall: in the panel (Admin Panel → Interface) the "Firewall Allowed IPs" feature is enabled. The lists are currently empty — nothing is restricted, but the mechanism is ready if some clients ever need to be limited to specific addresses.

![wg-easy panel with clients](images/wg-easy-clients.png)

---

## 11. Ad blocker (AdGuard Home)

AdGuard joins the same `wg` network as wg-easy, on the fixed address `10.42.42.43`. It publishes no ports to the outside — it is reachable only from within the VPN network.

```shell
cd /home/ops/stacks/adguard
```

Copy the compose file from [`examples/adguard/`](../examples/adguard/). Note:

- `./adguard_work` and `./adguard_conf` — data inside the stack directory (created automatically on first start);
- `external: true` — the `wg` network already exists (created by wg-easy), so wg-easy must be up first;
- there is deliberately no `ports` section — that is what keeps AdGuard unreachable from outside and prevents open-resolver abuse.

Start it:

```shell
sudo docker compose up -d
```

Initial setup, connected to the VPN, at `http://10.42.42.43:3000`. In the wizard: web interface on port `3000`, DNS server on port `53`, set a username and password.

Wiring to the VPN: in the wg-easy panel, set the clients' DNS to AdGuard's address `10.42.42.43`. After that, every new client config uses AdGuard as its DNS, and ads are filtered for all devices on the VPN. (Configs issued before this change must be recreated — the DNS is baked into them.)

Verify: connected to the VPN, the AdGuard panel's Query Log shows device requests, and the dashboard's "Blocked by filters" counter grows.

![AdGuard Home dashboard](images/adguard-dashboard.png)

All three stacks have `restart: unless-stopped`, so they come back automatically after a server reboot.

---

## 12. Home server (NUC) + Immich

Immich is deployed on the home Intel NUC (separate physical hardware with a 512 GB SSD). The reason for putting it here is the cost of disk space: the photo archive is large, and owning the hardware is cheaper than renting that much space in the cloud.

Deploying Immich means starting its container (Immich ships as a ready-made docker-compose set) and starting the service. Once running, Immich is available on the local network, and the phone app is configured for automatic photo upload.

Access from outside is through the VPN. The NUC has no public address and sits behind the home router (NAT). It connects to the VPN as a WireGuard client and keeps the connection permanently. SSH on the NUC accepts keys only (password login disabled).

The NUC uses a **split tunnel** — see [`examples/nuc/wg0.conf.example`](../examples/nuc/wg0.conf.example):

```ini
AllowedIPs = 10.8.0.0/24, 10.42.42.0/24
PersistentKeepalive = 25
```

- `AllowedIPs` on the client side is *routing*: only traffic to the VPN subnet and the VPN/DNS Docker network goes through the tunnel; everything else (including Immich's own internet traffic) goes out directly. It is not access control.
- `PersistentKeepalive = 25` sends a packet every 25 seconds so the home router keeps the NAT mapping open — without it the NUC would become unreachable from the VPN after a period of silence.

```shell
sudo systemctl enable --now wg-quick@wg0
```

Thanks to this, Immich and SSH to the NUC are reachable from any of my VPN-connected devices on its internal address — as if I were home. No port forwarding on the home router is needed.

![Immich web gallery over the VPN](images/immich-web.png)

<img src="images/immich-mobile.png" alt="Immich mobile app with auto-upload over the VPN" width="300">

---

## 13. Backups

The most important safeguard — encryption protects against theft, but not against data loss. The design follows the **3-2-1 rule**: three copies of the data, on two different media, one of them off-site.

![Backup flow: encrypted on the VPS, pulled by three machines](images/backup-flow.svg)

### 13.1. Encryption key (age)

Backups are encrypted **on the VPS, before they leave it**, with [age](https://age-encryption.org) in asymmetric mode:

- the **public key** lives on the VPS and can only encrypt — even a compromised server cannot decrypt its own backups;
- the **private key** stays with the administrator, is needed only for restoring, and is never stored on any server.

Generate the key pair on your own machine (not on the server):

```shell
age-keygen -o age-key.txt
```

The file contains the private key; the `# public key: age1…` line is the public key to put in the scripts. Keep at least two offline copies of `age-key.txt` (for example, a USB stick and a paper printout in a safe place) — **not only in Vaultwarden**, because Vaultwarden is what the key has to rescue.

### 13.2. Daily hot backup

Vaultwarden has a built-in `backup` command that takes a consistent SQLite snapshot of the live database — no downtime. (A plain copy of `db.sqlite3` from a running server is not a reliable backup: the latest writes may still be in `db.sqlite3-wal`.)

Install [`examples/backup/vw-backup.sh`](../examples/backup/vw-backup.sh) as `/usr/local/sbin/vw-backup.sh` (owner root, mode 700) and put your public key in it. It:

1. asks Vaultwarden for a consistent snapshot (`/vaultwarden backup`);
2. encrypts the newest `db_*.sqlite3` with the age public key to `/home/ops/backups/vw_DATE.sqlite3.age`;
3. deletes the plaintext snapshot;
4. deletes encrypted copies older than 14 days.

### 13.3. Monthly cold backup

Once a month, a full archive of `/home/ops/stacks` — all configs and data of all three stacks (Vaultwarden data, WireGuard keys, AdGuard settings, Caddy certificates, `.env`). Because the stacks are self-contained (step 8), this archive is a complete backup.

Install [`examples/backup/vw-monthly.sh`](../examples/backup/vw-monthly.sh) as `/usr/local/sbin/vw-monthly.sh` (owner root, mode 700). Key points:

- the containers are stopped during archiving, so the copy is consistent ("cold");
- `trap start_all EXIT` guarantees the services are started again even if the script fails halfway;
- start order wg-easy → adguard → vault (AdGuard needs the `wg` network);
- `tar … | age …` streams straight into encryption — no unencrypted archive is ever written to disk;
- local rotation: 180 days.

### 13.4. Schedule (root crontab)

```shell
sudo crontab -e
```

```
30 3 * * * /usr/local/sbin/vw-backup.sh
0 4 1 * * /usr/local/sbin/vw-monthly.sh
```

Daily at 03:30; the full archive on the 1st of every month at 04:00.

### 13.5. Off-site copies: pull model with a restricted key

Off-site copies are **pulled** by the destination machines; the VPS never pushes. The internet-facing VPS therefore holds no key that leads to the home network or any other machine. If the VPS is compromised, the attacker has no way "back" to them, and cannot delete or encrypt copies that were already pulled. Trust flows from the protected side to the exposed side, not the other way round.

Three machines pull the copies:

| Machine | How | Local rotation |
|---|---|---|
| Second VPS | cron, daily 05:00 | daily 30 days, monthly 365 days |
| Home NUC | cron | daily 30 days, monthly 365 days |
| Personal PC | manually (not always on, cron would miss runs) | — |

On each pulling machine, create a dedicated key without a passphrase (it is used by cron):

```shell
ssh-keygen -t ed25519 -f ~/.ssh/vps_backup -N ""
```

On the VPS, add its public part to `/home/ops/.ssh/authorized_keys` **with restrictions** — see [`examples/backup/authorized_keys.example`](../examples/backup/authorized_keys.example):

```
command="/usr/bin/rrsync -ro /home/ops/backups",restrict ssh-ed25519 AAAA... backup-pull-from-vps
```

- `command="/usr/bin/rrsync -ro /home/ops/backups"` — this key can only run rsync, read-only (`-ro`), and only inside `/home/ops/backups`;
- `restrict` — disables everything else (shell, PTY, port and agent forwarding).

Verify the restriction: an ordinary SSH session with this key must be refused:

```shell
ssh -i ~/.ssh/vps_backup ops@203.0.113.10
# rrsync error: Not invoked via sshd
```

Pulling machine crontab — see [`examples/backup/pull-crontab.example`](../examples/backup/pull-crontab.example):

```
0 5 * * * rsync -az -e "ssh -i /home/ubuntu/.ssh/vps_backup" ops@203.0.113.10:/ /home/ubuntu/vps-backups/ >> /home/ubuntu/backup-pull.log 2>&1
30 5 * * * find /home/ubuntu/vps-backups -maxdepth 1 -name 'vw_*.sqlite3.age' -mtime +30 -delete
45 5 * * * find /home/ubuntu/vps-backups/monthly -name 'stacks_*.tar.age' -mtime +365 -delete
```

- The source `ops@203.0.113.10:/` is relative: `rrsync` has locked the root to `/home/ops/backups`, so `/` means "the root of the allowed folder", not the server root.
- `-maxdepth 1` keeps the daily cleanup from touching `monthly/`; the `vw_*` name filter would not match `stacks_*` anyway.
- `rsync -a` preserves modification times, so the rotation on the pulling side counts from the original backup date.

### 13.6. Restoring

On a machine that has the private key:

```shell
# Vaultwarden database from a daily backup
age -d -i age-key.txt vw_20261202_033001.sqlite3.age > db.sqlite3
sqlite3 db.sqlite3 'PRAGMA integrity_check;'     # must print "ok"

# Everything from a monthly archive
age -d -i age-key.txt stacks_20261201_040001.tar.age | tar -x
```

To restore the whole system on a new VPS: repeat steps 1–7, unpack the monthly archive into `/home/ops`, (optionally) replace `vault/vw-data/db.sqlite3` with a newer daily snapshot and delete the old `db.sqlite3-wal` / `db.sqlite3-shm` next to it, point the DNS record to the new IP, and start the stacks in order wg-easy → adguard → vault. A backup that has never been restored is an assumption — test it regularly.

---

## 14. Updates

Each service is updated with a pair of commands from its own directory: first pull a fresh image, then recreate the container on it.

```shell
sudo docker compose pull
sudo docker compose up -d
```

Important: `docker compose up -d` without `pull` does NOT update — it uses the already-downloaded local image.

Before a major update, run the daily backup by hand (`sudo /usr/local/sbin/vw-backup.sh`): a new version may migrate the database schema on first start, and the only way back is a backup taken before the update.

A note on AdGuard: the update button in its web panel does not work under Docker (the image controls the version). Update only via `docker compose pull`.

Watch for updates on each project's releases page (GitHub → Watch → Releases). Major versions (for example wg-easy 15 → 16) should be updated deliberately, after reading the release notes, since they may contain breaking changes.
