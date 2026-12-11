# ubuntu-coder

Self-hosted [Coder](https://coder.com/) on `vmbr1-ubuntu-coder` (Proxmox VM
1031, `10.15.1.31`), served at https://coder.vmbr1.ingress.ragib.dev.

- Coder server + Postgres run from `docker-compose.yaml`.
- Workspaces are Docker containers on this VM, run with the
  [Sysbox](https://github.com/nestybox/sysbox) runtime so they can run their
  own Docker without `--privileged` (template: `templates/docker-sysbox/`).
- The public URL goes through the vmbr1 k3s cluster: an ExternalName Service
  and Ingress in `flux-deploy`, `clusters/vmbr1-k3s/services/local-proxy/coder-proxy.yaml`.
  No oauth2-proxy there on purpose: agents and the CLI use Coder's own tokens.

## VM

| | |
|---|---|
| Hostname | `vmbr1-ubuntu-coder` — keytree matches it against [server-keys](https://github.com/ragibkl/server-keys) (`vmbr1-*`), so the `vmbr1-` prefix matters |
| VMID | `1031`, following the ID→IP pattern of the k3s VMs (`1021` → `.21`) |
| IP | `10.15.1.31`, static via cloud-init (outside the dnsmasq DHCP range `.100–.200`) |
| CPU / RAM / disk | 4 vCPU (type `host`), 12 GB (no ballooning), 150 GB on `local-lvm` (2026-11-20: 8 → 12 GB, 100 → 150 GB for a second user) |

**Why Ubuntu:** Sysbox has no Alpine package; it supports Ubuntu, Debian and
Flatcar. Ubuntu 24.04 needs kernel 6.8+ and Sysbox 0.7.1+ (0.7.1 fixed Noble
mount failures). Check https://github.com/nestybox/sysbox/blob/master/docs/distro-compat.md
before changing either.

**RAM:** base ~0.7 GB (Ubuntu, dockerd, Sysbox) plus ~0.5–0.8 GB for Coder and
Postgres. Each Sysbox workspace adds ~0.2–0.3 GB (systemd, inner dockerd) and
~0.5 GB (VS Code server), then whatever runs in it — rust-analyzer 1–3 GB,
tsserver ~1 GB, builds spike beyond that. 8 GB is one heavy (Rust) or two light
workspaces at a time; `docker compose` stacks inside workspaces want 12–16 GB.
Watch `free -m` and grow the VM if it swaps.

**Swap:** 4 GB at `/swapfile`, swappiness 10 (`../ubuntu-common/setup-swap.sh`),
added 2026-10-02 after two global OOM kills in one day: the workspace container
had no memory limit and the VM had no swap, so a memory spike inside the
workspace (several chrome-devtools-mcp copies plus Chromium) took the whole VM
down to the OOM killer. The template now also caps each workspace at 6 GB of
RAM plus 3 GB of swap (`memory`/`memory_swap` in `main.tf`; since 2026-11-20
the owner's workspace gets 6 GB and others 3.5 GB, each plus half again in swap), so a spike is
killed inside the workspace, and Coder, Postgres and dockerd keep running.

**Disk:** each workspace's inner Docker keeps its images and layers in its own
`coder-<id>-docker` volume. That is what fills the disk, not home dirs.

## Setup

On a VM built as in `../ubuntu-common/README.md`:

```shell
cd homelab-vm/ubuntu-common
sudo ./setup.sh
sudo ./install-sysbox.sh
sudo ./setup-swap.sh

cd ../ubuntu-coder
sed -e "s/^DOCKER_GID=.*/DOCKER_GID=$(getent group docker | cut -d: -f3)/" \
    -e "s/^POSTGRES_PASSWORD=.*/POSTGRES_PASSWORD=$(openssl rand -hex 24)/" \
    sample.env > .env
chmod 600 .env
docker compose up -d
```

### First user

Whoever reaches a fresh Coder first gets to create the admin account, so
create it **before** the ingress exists (or with the ingress removed):

```shell
umask 077
openssl rand -base64 24 | tr -d "/+=" > ~/coder-admin-password
docker compose exec -T coder coder login http://localhost:7080 \
  --first-user-username ragib \
  --first-user-email <email> \
  --first-user-full-name "Ragib Badaruddin" \
  --first-user-password "$(cat ~/coder-admin-password)" \
  --first-user-trial=false
```

Log in on the web, change the password, delete `~/coder-admin-password`.

### GitHub login

Uses our own GitHub OAuth app; Coder's built-in default app is disabled
(Coder the company administers that one). Sign-ups are off, so GitHub login
only works for accounts that already exist.

1. https://github.com/settings/applications/new
   - Homepage URL: `https://coder.vmbr1.ingress.ragib.dev`
   - Authorization callback URL, exactly:
     `https://coder.vmbr1.ingress.ragib.dev/api/v2/users/oauth2/github/callback`
     (anything that isn't a prefix of this, on the same scheme and host,
     fails at GitHub with "The redirect_uri is not associated with this
     application")
   - leave device flow off
2. Put the client ID and a generated client secret in `.env`
   (`CODER_OAUTH2_GITHUB_CLIENT_ID`, `CODER_OAUTH2_GITHUB_CLIENT_SECRET`),
   then `docker compose up -d`.
3. Switch the existing password account to GitHub: `/settings/security` →
   **Single Sign On** → GitHub, confirm with the current password. The
   section only offers this while the account is still a password login.
   Check with `docker compose exec coder coder users show <user> -o json`
   (`login_type`). Done for `ragibkl` on 2026-09-27.

### Template

The CLI inside the container is logged in as the admin after the step above:

From inside a workspace, whose `coder` CLI is already logged in as you:

```shell
coder templates push docker-sysbox --directory templates/docker-sysbox --yes
```

Or on the VM, through the server container (its CLI needs a `coder login`
first):

```shell
docker compose cp templates/docker-sysbox coder:/tmp/docker-sysbox
docker compose exec -T coder coder templates push docker-sysbox \
  --directory /tmp/docker-sysbox --yes
```

A push doesn't touch running workspaces. They pick up the new version when
you update or restart them.

The startup script ends by running any executables in
`~/.config/coder/startup.d/` (persistent home), so each user can start their
own things on workspace start without changing the template. Hooks must
background anything long-running and redirect its output. Example: the
vmbr2 kubectl tunnel, a loop around `ssh -N vmbr2-socks` (a `~/.ssh/config`
entry with `DynamicForward 127.0.0.1:1080` through both routers), started by
`~/.config/coder/startup.d/vmbr2-tunnel`.

Non-interactive `coder create` needs `--use-parameter-defaults`: the
JetBrains module adds an IDE-selection parameter that otherwise waits for a
prompt forever.

## Wildcard app URLs

`CODER_WILDCARD_ACCESS_URL=*.coder.vmbr1.ingress.ragib.dev` serves workspace
apps and forwarded ports on their own subdomains, e.g. port 3000 of workspace
`dev` (agent `main`) at `https://3000--main--dev--ragibkl.coder.vmbr1.ingress.ragib.dev`.

- **DNS** (ClouDNS): explicit `coder.vmbr1.ingress.ragib.dev` and
  `*.coder.vmbr1.ingress.ragib.dev` CNAMEs to `vmbr1.ingress.ragib.dev`.
  The `*.vmbr1.ingress.ragib.dev` wildcard no longer covers them: the
  `_acme-challenge.coder.vmbr1.ingress.ragib.dev` CNAME below makes
  `coder.vmbr1.ingress.ragib.dev` exist in the zone, and a DNS wildcard
  never answers for a name that exists or anything under it.
- **Cert**: `coder-wildcard-ingress` in flux-deploy
  (`services/local-proxy/coder-proxy.yaml`), issued by the `letsencrypt-dns`
  ClusterIssuer via acme-dns (DNS-01), with
  `_acme-challenge.coder.vmbr1.ingress.ragib.dev` CNAMEd to its acme-dns
  registration.

## Backup

Coder's Postgres (users, templates, workspace records, the workspace SSH key
the servers trust) is dumped nightly at 03:30 +08:00 and backed up with
restic to Wasabi bucket `ragib-coder-backup` (versioned; IAM user
`coder-backup` can't delete old versions). Kept: 14 daily, 8 weekly,
12 monthly. Each run pushes to Gatus `backup_coder-db`, which alerts on
Telegram on a failure or a missed night. Files in `backup/`.

- **Install:** create `/etc/coder-backup/env` from `backup/sample.env`
  (root, mode 600), then `cd backup && ./install.sh`.
- **Run now:** `systemctl start coder-db-backup && journalctl -u coder-db-backup -n 30`.
- **The restic password** is the only way to read the backups. Copies: the
  user's password manager and `~/.config/wasabi/coder-backup.env` in the
  workspace (same disk as this VM, so not enough on its own).
- The last dump also stays at `/var/backups/coder-db/coder.dump`.

**Restore** (as root):

```sh
set -a; . /etc/coder-backup/env; set +a
restic snapshots --tag coder-db
restic restore latest --tag coder-db --target /tmp/r
cd /home/ragib/homelab-vm/ubuntu-coder
docker compose stop coder
docker compose exec database dropdb -U coder coder
docker compose exec database createdb -U coder coder
docker compose exec -T database pg_restore -U coder -d coder --no-owner \
  < /tmp/r/var/backups/coder-db/coder.dump
docker compose start coder
```

Restore tested 2026-10-03 into a throwaway `postgres:17` container: row
counts matched the live database.

## Android test devices over USB

The spare Android phone (realme RMX3941) and tablet (Redmi Pad SE) are
plugged into the Proxmox host and passed through to this VM, so the
workspace can drive them with adb over USB instead of Wi-Fi only. Set up
2026-10-24. Files in `adb-usb/`.

- **Proxmox:** passed through by physical port, not vendor:product, because
  Android changes its USB product ID with the USB mode (charging, file
  transfer):
  `qm set 1031 -usb0 host=3-1 -usb1 host=3-2.2` (tablet on host port 3-1,
  phone on 3-2.2 behind a hub). USB hotplugs into the running VM; no
  restart. If a cable moves to another port, find it with `lsusb -t` on the
  host and update `usb0`/`usb1`. Nothing changes on the network side.
- **This VM:** `adb-usb/install.sh` (as root) installs platform-tools in
  `/opt/platform-tools`, a udev rule giving group `plugdev` access to the
  realme/OPPO (`22d9`) and Xiaomi (`2717`) devices, and `adb-server.service`
  (adb server as `ragib`, VM localhost only). Its key is
  `~ragib/.android/adbkey`: each device asks once to allow it ("Always
  allow from this computer"). Keep platform-tools at the workspace's
  version: an adb client restarts a server that doesn't match.
- **Workspace:** copies of its scripts are in `adb-usb/workspace/`
  (installed in `~/.local/bin/`, plus `~/.config/coder/startup.d/adb-devices`).
  `adb-usb-tunnel` keeps `127.0.0.1:5038` forwarded to this VM's adb server;
  `dadb` runs adb against the phone (default) or tablet
  (`ADB_SERIAL=tablet`), over USB when this VM sees the device and over
  Wi-Fi otherwise (USB serials in `~/.config/test-devices.env`, from
  `sample-test-devices.env`; kept out of this public repo);
  `adbup` starts both tunnels and restores fixed-port Wi-Fi adb
  (`tcpip 5555`) over USB after a device reboot.
- **Check:** `systemctl status adb-server`, `sudo -u ragib /opt/platform-tools/adb devices -l`.
  From the workspace: `ADB_SERVER_SOCKET=tcp:127.0.0.1:5038 adb devices -l`.

## Upgrading

- **Coder:** bump `CODER_VERSION` in `.env` (stable channel:
  https://github.com/coder/coder/releases/latest), then
  `docker compose pull && docker compose up -d`.
- **Sysbox:** bump the version and checksum in
  `../ubuntu-common/install-sysbox.sh`, stop everything
  (`docker compose down` and all workspaces), re-run it.

## Not done yet

- **Agents hairpin through the VPS.** Workspace agents reach Coder via the
  public URL (VPS → frp → cluster → VM) even though Coder is on the same VM.
  Fine for now; if latency matters, point agents at the VM directly.

## Isolated workspaces (internet only)

Owners listed in the template's `local.isolated_owners` (2026-11-30:
`izzthedude`) get their workspace on Docker network `coder-isolated`
(172.26.0.0/24, inter-container traffic off) with public DNS (1.1.1.1,
9.9.9.9). `isolated-net.sh`, installed as `/usr/local/sbin/coder-isolated-net`
and run at boot by `coder-isolated-net.service`, creates the network and drops
its traffic to private ranges (vmbr networks, pve, other Docker networks,
incl. other workspaces and the owner's browser) and new connections to this
VM. The agent uses the public access URL, so it needs nothing private.
Tested from the workspace: internet and the Coder URL work; router, k3s
nodes, storage VM, pve, this VM and other workspaces are blocked.

Adding someone: `coder users create --username X --email <GitHub primary
email> --login-type github` (signups stay off), then `coder users activate X`
(a never-logged-in user is "dormant" and its workspace agent gets 401 "User
is not active"), then `coder create X/dev --template docker-sysbox
--parameter claude_remote_control=true`. For internet-only, add X to
`isolated_owners` and push the template first.

## Unattended upgrades and needrestart

`needrestart/coder.conf` goes to `/etc/needrestart/conf.d/coder.conf`. It stops
unattended upgrades from restarting sysbox, containerd and Docker. On
2026-12-09 a libc6 update restarted them under running workspaces: sysbox
containers then lost sysbox-fs (`uptime`: "Transport endpoint is not
connected") and their inner Docker failed every mount ("function not
implemented"). Recovery is restarting the workspace containers, simplest by
rebooting the VM. With the rule those services just wait for the next
planned reboot (`/var/run/reboot-required`).
