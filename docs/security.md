# Security and Risk Analysis

This is the most important part of the project, because here it faced real threats rather than hypothetical ones.

## The real threat landscape: bot attacks

As soon as the server got a public address, automated attacks against it began. The logs show thousands of attempts to guess the SSH password from hundreds of different IPs around the world (trying to log in as `root`, `admin`, `devops`, and so on). This is not a targeted attack — it is the background noise of the internet: bots continuously scan every server in sequence.

![fail2ban statistics and top brute-force sources](images/fail2ban-stats.png)

## Protecting SSH: from fail2ban to key-only login

The first measure was fail2ban — a tool that bans an IP after several failed login attempts. It works and clearly shows how many attacks are repelled every day.

But fail2ban has a weak spot: a slow distributed brute force (a few attempts each from thousands of different IPs) slips under the per-address limit. So as the primary defence I moved away from it to a more modern standard: SSH login with trusted keys only, with password authentication fully disabled (`PasswordAuthentication no`). A password can be brute-forced; a key practically cannot. This is standard SSH security practice today.

fail2ban was kept in the system deliberately — as a demonstration of how brute-force bots operate and what the real threat picture looks like. Its statistics are illustrative learning material, not the actual line of defence (the line of defence is the disabled password).

## Least privilege: no root

The bots in the logs try `root` first — and for good reason: root has full control of the server. So nothing is administered as root:

- **A separate admin user `ops`** with `sudo`. Privileges are raised only for the specific command that needs them.
- **Hardened SSH** in a dedicated drop-in file `/etc/ssh/sshd_config.d/00-hardening.conf`:

  ```
  PermitRootLogin no
  PasswordAuthentication no
  AllowUsers ops
  ```

  Direct root login is refused, passwords are not accepted at all, and only `ops` may log in. The `00-` prefix matters: these files are read in alphabetical order and for most SSH directives the first value wins, so `00-hardening.conf` overrides cloud-init's `50-cloud-init.conf`, which can re-enable password login. Verified: `ssh root@…` is refused.
- **`ops` is deliberately not in the `docker` group.** Membership in that group is effectively root: anyone in it can start a container that mounts the entire host file system. `ops` runs Docker via `sudo`, so a stolen SSH key alone is not enough — the sudo password is needed as well.
- **Self-contained stacks** in `/home/ops/stacks`, each keeping all of its data inside its own directory (bind mounts, not named Docker volumes). Besides making backups simple, this means there are no forgotten data copies scattered around the system.

The migration from root was done by **copying** the stacks, not moving them: the old copy stayed untouched until the new one was running and verified, so rollback was always possible.

## Real incidents and lessons

Several mistakes were made along the way, and each gave a concrete lesson.

**A password was sent unencrypted.** Early on, I logged into a web panel over plain HTTP by IP address — so the password travelled the network in clear text. Lesson: admin panels must never be reachable over an unencrypted connection. Action taken: all panels are accessed only through the VPN or an SSH tunnel, and public panel ports are closed. The wg-easy panel still speaks HTTP (`INSECURE=true`), but only inside the encrypted WireGuard or SSH tunnel.

**Forgotten master password.** Because the master password is entered rarely, I forgot it, and recovering access to the old vault was impossible — which is exactly the point of zero-knowledge encryption. Lesson: critical passwords must be stored reliably (for example, physically), not left to memory. Action taken: the master password is recorded in a safe place, and two-factor authentication is enabled.

**Docker bypasses the system firewall.** I discovered that when Docker publishes ports it writes its own rules that bypass the standard firewall (ufw) — so a port can be "open" even if ufw is configured to close it. Lesson: you cannot rely on a single firewall layer. Action taken: critical ports are also controlled at the Vultr cloud firewall, and internal services publish no ports to the outside at all.

**No backups.** For a while there were no backups at all — and the biggest threat to the family's passwords is not a breach (the vault is encrypted) but data loss. Action taken: an encrypted 3-2-1 backup system (next section).

## Backups as a security measure

Backups protect against the threat that encryption cannot: losing the data. They are designed with the same principles as the rest of the system.

- **3-2-1.** The original plus local rotation on the VPS, and copies on three other machines (a second VPS, the home NUC, a personal PC) — different hardware, different locations.
- **Hot and cold.** A daily consistent snapshot of the Vaultwarden database without downtime, and a monthly full archive of all stacks with the services briefly stopped.
- **Encrypted before leaving the server, asymmetrically.** Backups are encrypted with the `age` *public* key on the VPS. The public key can only encrypt; the private key exists only with me and is needed only to restore. One of the destinations is a rented VPS that I do not fully trust — it only ever sees ciphertext.
- **Pull, not push.** The destinations fetch the copies; the VPS never connects to them. The internet-facing server holds no key leading to my home network or other machines, and cannot delete copies that have already been pulled.
- **A key that can do one thing.** The pulling machines use an SSH key restricted in `authorized_keys` with `command="/usr/bin/rrsync -ro /home/ops/backups",restrict`: read-only rsync inside one folder, no shell, no forwarding. Verified: opening an ordinary session with this key fails with `rrsync error: Not invoked via sshd`.

The full setup is in [deployment step 13](deployment.md#13-backups).

## VPN: split tunnel and per-client firewall

The home NUC is a WireGuard client with a **split tunnel**: `AllowedIPs = 10.8.0.0/24, 10.42.42.0/24`, so only internal traffic goes through the VPN. It is important to name this correctly: `AllowedIPs` on the client is *routing*, not network segmentation — it decides what the client sends into the tunnel, not what others may reach. `PersistentKeepalive = 25` keeps the connection alive behind the home router's NAT.

Real access control would happen on the server: wg-easy's per-client firewall ("Firewall Allowed IPs") is enabled but its lists are empty. That is a conscious decision for the current threat model — every device on the VPN is my own, and the NUC accepts SSH keys only — so isolating clients from each other would add complexity without real benefit. The mechanism is ready if that changes (for example, when family devices join).

## The minimal attack surface principle

The decision that runs through the whole architecture: only what genuinely must be public is exposed to the outside — the password manager (so the apps can reach it from anywhere) and the VPN port. Everything else — photos, the DNS panel, the VPN panel, the home server — is reachable only from the VPN. What is not exposed to the internet cannot be attacked from the internet.

The same applies to people: Vaultwarden registration is closed (`SIGNUPS_ALLOWED: "false"`), so strangers cannot create accounts on the public server. New family accounts are opened temporarily and closed again.

## Known gaps and next steps

Being honest about what is not done yet:

- **The Immich photo archive has no backup yet** — it exists only on the NUC's SSD. This is the next priority.
- Container images use `:latest` instead of pinned versions, and there is no monitoring or alerting (including for failed backups).
- A full restore from backup has not been rehearsed yet.
