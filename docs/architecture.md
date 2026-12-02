# Architecture

## Two nodes instead of one

The most important decision in this project is splitting the workload across two nodes.

**VPS (public part).** Hosts the services that must be reachable from outside or always online: the password manager, the VPN server, and the DNS filter. The VPS has a static public IP and does not depend on my home internet connection.

**Home server — Intel NUC (private part).** Hosts Immich with the photo archive. The reason is simple: storage is expensive. A photo archive is tens to hundreds of gigabytes. Renting a VPS with that much disk is costly, while a home NUC with a 512 GB SSD provides that space as a one-time hardware purchase. The NUC has no public address and sits behind the home router (NAT) — it is not visible from the internet at all.

![Architecture diagram](images/architecture.png)

## How the VPN ties everything into one network

The key idea of the architecture: the VPN is not just "to hide traffic" — it works as a hub that joins scattered devices into one virtual network.

The VPN server runs on the VPS. The home NUC keeps a permanent connection to it as a client. My personal devices are clients too. As a result, they all end up on the same private subnet. When I am connected to the VPN, I can reach the home NUC on its internal address — open Immich or log in over SSH — as if I were physically home on the same Wi-Fi, even though I may be in another country.

This elegantly solves the problem of reaching a server behind NAT: there is no need to forward ports on the home router or to have a static home IP. The home stays invisible to the internet, and access is limited to whoever is on the VPN.

## Technology choices and why

**WireGuard (via wg-easy).** A modern VPN protocol: fast, simple, runs in the Linux kernel. wg-easy adds a convenient web panel with QR codes, so non-technical family members can be connected with a single scan.

**Caddy (reverse proxy).** Automatically obtains and renews Let's Encrypt TLS certificates. This removes an entire class of manual certificate work.

**AdGuard Home (DNS).** Filters ads and trackers at the DNS level — so it applies to every device on the VPN at once, without installing a blocker in each browser.

**Docker.** Every service runs in a container. This isolates them from each other, simplifies updates and migration, and makes the configuration reproducible.

**Vultr (VPS provider).** Chosen for the low price of the cheapest plan with a public IPv4 address and for the provider's reliability. A deciding factor was prior successful experience renting a VPS from Vultr and configuring its firewall.

## Self-contained stacks

On the VPS each service is a "stack" in its own directory under the unprivileged admin user: `/home/ops/stacks/vault`, `/home/ops/stacks/wg-easy`, `/home/ops/stacks/adguard`. Every stack keeps **all** of its data inside its directory as bind mounts (`./vw-data`, `./etc_wireguard`, `./adguard_conf`, …) rather than in named Docker volumes hidden in `/var/lib/docker`.

This gives two properties at once:

- **Backup = archive the folder.** There is nothing outside the stack directory that must be remembered.
- **Portability.** Moving a stack to another server is copying one folder and running `docker compose up -d`.

The stacks depend on each other in one place: wg-easy creates the `wg` network (`10.42.42.0/24`), and AdGuard attaches to it as an external network. So wg-easy always starts first.

## Backup architecture

Backups follow the 3-2-1 rule and are built around two ideas: **encrypt before data leaves the server**, and **let the safe side pull from the exposed side**.

![Backup flow](images/backup-flow.svg)

- The VPS produces two kinds of backups: a daily *hot* snapshot of the Vaultwarden database (no downtime) and a monthly *cold* archive of all stacks (services briefly stopped for consistency).
- Both are encrypted on the VPS with the public key of an `age` key pair. The private key is never on any server, so neither the VPS nor any machine that stores the copies can read them.
- Three machines — a second VPS, the home NUC, and a personal PC — pull the encrypted files over SSH with a key that only permits read-only rsync of the backup folder. The VPS holds no credentials for any of them.

**Why age.** `age` is a small, modern file-encryption tool with a single job. Its asymmetric mode fits a server perfectly: the server needs only the ability to encrypt, never to decrypt.

**Why pull instead of push.** With push, the internet-facing server would need write access to the backup destinations — and an attacker who takes over the server would get that access too, including the ability to delete or encrypt the backups. With pull, the trust direction is reversed: protected machines reach out to the exposed one, never the other way round.
