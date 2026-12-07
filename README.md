# homelab

Personal homelab infrastructure-as-config: Docker Compose stacks fronted by a
Caddy reverse proxy on a single host. There is no application code or build
step — everything is `compose.yaml` files, a Caddyfile, and env files.

The real domain is kept out of the repo. Caddy reads it from the `DOMAIN` env
var (`{$DOMAIN}` placeholders in the Caddyfile); `example.com` stands in for it
below. Internal services live on `*.dev.example.com` (LAN-only wildcard DNS),
public ones on `*.example.com` via a Cloudflare Tunnel.

## Services

| Stack | Service | Subdomain | Description |
|-------|---------|-----------|-------------|
| **caddy** | Caddy | — | Reverse proxy, wildcard TLS via Cloudflare DNS-01, CrowdSec bouncer |
| | CrowdSec | — | Intrusion detection feeding the Caddy bouncer |
| **core** | Pi-hole | `pihole.dev.example.com` | Network-wide ad-blocking DNS |
| | Dozzle (+ socket proxy) | `dozzle.dev.example.com` | Real-time Docker log viewer, read-only (basic_auth) |
| | Homepage | `home.dev.example.com` | Application dashboard, configured in `compose/core/homepage/` |
| **monitoring** | Grafana | `grafana.dev.example.com` | Dashboards: service uptime, containers, host, traffic |
| | Prometheus (+ cAdvisor, node-exporter, blackbox-exporter) | — | Metrics + per-service HTTP probes feeding Grafana |
| **arr** | Gluetun | — | VPN gateway (AirVPN, WireGuard) |
| | qBittorrent | `qbittorrent.dev.example.com` | Torrent client (via VPN) |
| | Sonarr / Radarr / Lidarr | `sonarr.` / `radarr.` / `lidarr.dev.example.com` | TV / movie / music management (via VPN) |
| | Bazarr / Prowlarr | `bazarr.` / `prowlarr.dev.example.com` | Subtitles / indexers (via VPN) |
| **seerr** | Seerr | `seerr.dev.example.com` | Media requests |
| **homeassistant** | Home Assistant | `homeassistant.dev.example.com` | Home automation (host network, for device discovery) |
| **jellyfin** | Jellyfin | `jellyfin.dev.example.com` | Media server (LAN only — no tunnel, see below) |
| **immich** | Immich | `immich.dev.example.com` | Photo/video backup |
| **navidrome** | Navidrome | `navidrome.dev.example.com` | Music streaming (Subsonic API) |
| **spotisync** | spotisync | `spotisync.dev.example.com` | Watches Spotify playlists, downloads new tracks into `dj/<playlist>/` ([app repo](https://github.com/tpatzelt/spotisync)) |
| **filebrowser** | File Browser | `filebrowser.dev.example.com` | Web file manager for all of `/mnt/storage` |
| **vaultwarden** | Vaultwarden | `vaultwarden.dev.example.com` | Password manager (Bitwarden-compatible) |
| **utilities** | Karakeep | `karakeep.dev.example.com` | Bookmark manager (+ Meilisearch, Chrome) |
| | ip-tracker | `iptracker.dev.example.com` | Public-IP change tracker |
| **job-agent** | job-agent | `jobagent.dev.example.com` | Telegram job-application agent (+ read-only monitoring dashboard) |
| **isponsorblocktv** | iSponsorBlockTV | — | Skips SponsorBlock segments + ads on YouTube TV apps (outbound-only, no UI) |
| **cloudflared** | cloudflared | — | Cloudflare Tunnel — the only public ingress |
| **annabel-rene** | Wedding site | `annabel-rene.example.com` | Public static site, served through the tunnel |
| **birthday-bash** | birthday-bash | `jonas.example.com` | Static browser game (nginx), stateless, served through the tunnel |
| **pendel** | pendel-web, pendel-scheduler, pendel-telegram | `pendel.example.com` | BVG/S-Bahn commute disruption alerts via Telegram/ntfy ([app repo](https://github.com/tpatzelt/mein-pendel)), served through the tunnel |
| **bikes** | bikes | `bikes.example.com` | "Wie Berlin radelt": nextbike availability collector + nightly-rebuilt public site ([app repo](https://github.com/tpatzelt/berlin-bike-data)), served through the tunnel |
| **reel-recipes** | reel-recipes | `rezepte.example.com` | Instagram recipe reels turned into step-by-step recipes with stills ([app repo](https://github.com/tpatzelt/reel-recipes)), served through the tunnel |
| _external_ | NIGHTSHIFT | `nightshift.dev.example.com` | Autonomous Claude Code runner — dashboard, charter queue (basic_auth) |

The last row is not a stack in this repo. NIGHTSHIFT lives in its own repository,
deployed from `~/nightshift` with its own Compose project; its `web` container joins
`nightshift_network`, which only Caddy and blackbox-exporter share, so the rest of
`caddy_network` cannot reach it. `scripts/check.sh` carries it in the
`EXTERNAL` allowlist of its Caddyfile-upstream check. Reaching that dashboard means
queueing charters — each one arms agent containers that spend real Claude quota
against the repositories under `~/coding` — so it carries `basic_auth`
(`NIGHTSHIFT_AUTH_USER`/`NIGHTSHIFT_AUTH_HASH` in `secrets/.caddy.env`) on top of the
LAN-only `*.dev` wildcard, and it must not be given a cloudflared ingress rule.

## Architecture

```
                        Internet
                            │
              Cloudflare Tunnel (cloudflared)          ← no forwarded router ports
                            │ public_network
             ┌──────────────▼──────────────┐
   LAN ─────►│      Caddy (80/443)         │──── public_network ──► the 5 public sites
             │  wildcard TLS · CrowdSec    │
             │  security headers · logs    │
             └──────────────┬──────────────┘
                            │ caddy_network
      ┌─────────────────────┴──────────────────────┐
      │                                            │
  internal services      gluetun ◄─ gluetun_network
  (pihole, immich,       (VPN)      qbittorrent, sonarr,
  jellyfin, vault-                  radarr, lidarr,
  warden, …)                        bazarr, prowlarr
```

- **caddy_network** (external, create once): the internal services behind Caddy.
- **public_network** (external, create once): cloudflared and the five public
  sites, plus `blackbox-public`, which probes them. Only Caddy is on both
  networks, so a compromised public site can reach Caddy and the other public
  sites but no internal service.
- **nightshift_network** (external, create once): Caddy, blackbox-exporter and
  the Nightshift dashboard, which has no login of its own.
- **gluetun_network**: *arr services run with `network_mode: service:gluetun`,
  so all their traffic exits through the VPN. Caddy proxies to `gluetun:<port>`
  for them, not to their container names.
- **`*.dev` is LAN-only by source address**: Caddy aborts any `*.dev` request
  that does not come from `192.168.0.0/16`, which shuts out the tunnel and
  every container. Containers must call each other by container name, not by
  `*.dev` URL.
- **Cloudflare Tunnel** is the only path in from the internet. It terminates at
  `https://caddy:443` (not the app container) so public traffic still passes
  CrowdSec, the security headers, and the access log. Jellyfin is deliberately
  not tunnelled — Cloudflare's ToS forbids video streaming over the free CDN.
- All persistent state lives under `/opt/dockerdata/<service>`; media/user data
  under `/mnt/storage`, where the top-level folder decides the backup policy:

  | Path | Contents | Backed up |
  |---|---|---|
  | `data/documents/` | personal and work documents, `secrets/` | yes |
  | `data/photos/immich/` | Immich library (app-managed) | yes |
  | `data/photos/archive/` | pre-Immich photos and phone dumps; Immich external library (`/external/archive`, ro) | yes |
  | `data/music/`, `data/audiobooks/`, `data/videos/` | own music (Navidrome, spotisync `dj/`), audio plays, home videos | yes |
  | `data/archive/` | old zips, repos, misc dumps | yes |
  | `media/` | Jellyfin/*arr library and downloads (hardlinked) | no, re-obtainable |
  | `software/` | games, ISOs/installers, ML models | no, re-obtainable |
  | `backups/` | other machines' backups (popbook) | no |
  | `claude-work/` | scratch / one-off work | no |

  Put new things where their backup policy belongs: anything irreplaceable
  goes under `data/`, anything that can be re-downloaded goes outside it.

## Secrets

Real env files live in `secrets/*.env` (gitignored). Each stack's
`compose/<name>/.env` is a symlink into `secrets/`, and `secrets/*.env.example`
are the checked-in templates. The cloudflared tunnel config and credential both
live outside the repo under `/opt/dockerdata/cloudflared/` (`config.yml` carries
the tunnel UUID + hostnames, `creds.json` the credential); the directory is
bind-mounted into the container and `compose/cloudflared/config.yml.example` is
the tracked template to copy from.

## Quick Start

1. **Create env files from the templates:**
   ```bash
   for f in secrets/.*.env.example; do cp "$f" "${f%.example}"; done
   # edit each secrets/*.env with real values (incl. DOMAIN in .caddy.env)
   ```

2. **Symlink them into the stacks** (repeat per stack; cloudflared needs none):
   ```bash
   for d in annabel-rene arr birthday-bash caddy core filebrowser homeassistant immich isponsorblocktv jellyfin job-agent monitoring pendel bikes reel-recipes seerr spotisync utilities vaultwarden; do
     ln -s "../../secrets/.$d.env" "compose/$d/.env"
   done
   ln -s ../../secrets/.navidrom.env compose/navidrome/.env   # filename typo is intentional
   sudo install -Dm644 compose/cloudflared/config.yml.example \
     /opt/dockerdata/cloudflared/config.yml  # then edit with the real tunnel UUID + hostname
   ```

3. **Create the three shared networks:**
   ```bash
   docker network create caddy_network
   docker network create public_network
   docker network create nightshift_network
   ```

4. **Start stacks (order matters: caddy → core → the rest):**
   ```bash
   docker compose -f compose/caddy/compose.yaml up -d
   docker compose -f compose/core/compose.yaml up -d
   for s in arr cloudflared homeassistant immich isponsorblocktv jellyfin job-agent monitoring navidrome filebrowser seerr vaultwarden utilities annabel-rene birthday-bash pendel bikes reel-recipes spotisync; do
     docker compose -f compose/$s/compose.yaml up -d
   done
   ```

> **Gotcha:** after editing `compose/caddy/Caddyfile` (or any other single-file
> bind mount), `caddy reload` is not enough — editors replace the file's inode
> and the container keeps the old one. Force-recreate instead:
> `docker compose -f compose/caddy/compose.yaml up -d --force-recreate caddy`

## Validation

`scripts/check.sh` runs an offline validation harness over the whole repo:
`docker compose config` on every stack, env-template completeness,
`caddy validate` plus Caddyfile-upstream/compose consistency (gluetun- and
network-aware), a blackbox probe for every Caddy upstream,
autorestic `LOCATIONS` sync, README service-table coverage, shellcheck,
yamllint (config in `.yamllint`), and a warn-only image-pinning report.

```bash
./scripts/check.sh
```

It needs Docker and python3 and reads **no real secrets** — dummy env files
are generated from `secrets/*.env.example` into a temp dir and cleaned up.
shellcheck/yamllint are used from PATH when installed, otherwise via their
Docker images. CI (`.github/workflows/check.yml`) runs the same script on
every push and pull request.

## Updates

Image version bumps arrive as automated [Renovate](https://docs.renovatebot.com/)
pull requests (config: `.github/renovate.json5`), batched weekly. The same
`check.sh` CI runs on each PR and gates auto-merge, but it only validates
config (`docker compose config`, `caddy validate`, cross-file invariants) —
**not** that the new image actually runs on the host, so still compare a bump
against the running container before recreating. Every image is pinned;
`renovate.json5`'s ignore list is the source of truth for the intentionally
unpinned ones (the owner's personal `ghcr.io/tpatzelt/*` images, deployed by
their own pipelines).

## Monitoring

`compose/monitoring` runs Prometheus + Grafana at `grafana.dev.example.com`
(login: `GF_SECURITY_ADMIN_*` in `secrets/.monitoring.env`, read on first start
only). Four provisioned dashboards, in the **Homelab** folder:

- **Homelab Overview** (home page) — UP/DOWN tile per service, availability
  history, uptime % over the selected range, top containers, host gauges.
- **Containers** — CPU / memory / network / disk I/O / OOM kills per
  container (cAdvisor), filterable by stack.
- **Host** — CPU, memory, disks, NIC, temperatures (node-exporter).
- **Traffic & Security** — Caddy requests / status codes / p95 latency per
  site, CrowdSec bans, Cloudflare tunnel health.

"Up" comes from blackbox-exporter probing each service at the same upstream
Caddy proxies to (list in `compose/monitoring/prometheus/prometheus.yml` —
`check.sh` fails if a Caddy route has no probe line there). Dashboards are files in
`compose/monitoring/grafana/dashboards/`; Grafana refuses UI saves to them,
so edit the JSON (or save a copy in the UI and export it back).

## Backups

Automated via [autorestic](https://autorestic.vercel.app/):
- Config: `autorestic/.autorestic.yml`; restic password in
  `secrets/.autorestic.env` (template checked in).
- Locations: `/mnt/storage/data` (user data), `/opt/dockerdata` (service
  state), `secrets/` (env files).
- Runs weekly from root's crontab via `autorestic/autorestic.sh`, which mounts
  the backup HDD on demand and unmounts afterwards — `/mnt/backup` being empty
  between runs is expected.
- The `docker-data` location's hook stops all containers except `pihole`
  during the snapshot and restarts them after.

**Restoring after a drive failure:** see [`RESTORE.md`](RESTORE.md) for the
disaster-recovery runbook — what you must keep off-machine (above all, the
restic repo password), and step-by-step restore commands.

## VPN Leak Monitoring

Every service in the `arr` stack routes through gluetun's network namespace,
so a leak means either that binding came undone or gluetun's kill switch is
not in place. `scripts/vpn-egress-check.sh` verifies both, structurally and
empirically:

```bash
./scripts/vpn-egress-check.sh
```

It checks that gluetun is running, that its `iptables`/`ip6tables` default
policies are `DROP`, that every dependent container really shares gluetun's
netns (`network_mode: service:gluetun` shows up as `container:<id>`), and that
the public IP seen from inside qBittorrent differs from the host's own. Exit 0
means no leak; exit 1 means leaking, or that it could not prove otherwise. A
tunnel that is down but firewalled reports as safe, not as a leak.

Monitoring is the same Healthchecks.io dead-man pattern as backups: the ping
URL goes in `secrets/.vpn-egress.env` (template checked in, no symlink — it is
not a compose stack), and pings are simply skipped if unset. Use a **separate**
check from the backup one so a leak alert is not mistaken for a backup alert.

What it does **not** catch is the few-second window at container start where
gluetun's `ESTABLISHED,RELATED` accept rule lets a connection opened before the
firewall loads survive it (fixed upstream only on `:latest`, after v3.41.1).
What closes that window is `depends_on: gluetun: condition: service_healthy` on
every dependent service — keep it there when adding one. qBittorrent has a
second layer: its `Session\Interface=tun0` binding means it has no socket at
all when the tunnel is absent.

## Hardware

**Acer Veriton N4640G**
- CPU: Intel Celeron G3900T @ 2.60GHz (2 cores)
- RAM: 32 GB DDR4
- Storage:
  - 232 GB SSD (system, LVM — includes `/opt/dockerdata`)
  - 3.6 TB HDD (`/mnt/storage`) — media and user data
  - 1.8 TB HDD — autorestic backup target, mounted on demand at `/mnt/backup`

## Host Configuration Notes

### Pi-hole / systemd-resolved
- Set `DNSStubListener=no` in `/etc/systemd/resolved.conf`, then
  `sudo systemctl restart systemd-resolved`.
- Fritzbox DHCP DNS: [Pi-hole Fritzbox guide](https://docs.pi-hole.net/routers/fritzbox/#distribute-pi-hole-as-dns-server-via-dhcp)

### Cron
- The backup job lives in root's crontab (`sudo crontab -e`) and calls
  `autorestic/autorestic.sh`.
- The VPN leak check lives in **tim's** crontab (`crontab -e`, no sudo — it
  only needs docker-group access) and calls `scripts/vpn-egress-check.sh`
  every 10 minutes, appending to `~/logs/vpn-egress-check.log`:
  ```cron
  */10 * * * * /home/tim/coding/homelab/scripts/vpn-egress-check.sh >> /home/tim/logs/vpn-egress-check.log 2>&1
  ```
  At 144 runs/day that log grows ~35 MB/year, so it is rotated like the backup
  one via `/etc/logrotate.d/vpn-egress-check` (needs sudo once):
  ```
  /home/tim/logs/vpn-egress-check.log {
      monthly
      rotate 3
      compress
      missingok
      notifempty
      copytruncate
  }
  ```
- The pihole-exporter watchdog also lives in tim's crontab and calls
  `scripts/pihole-exporter-watchdog.sh` every 2 minutes. It restarts the
  exporter when Prometheus has had no successful scrape of it for 3 minutes
  while Pi-hole is healthy (v1.2.0 can wedge until restart; see the script
  header). It prints only when it acts, so its log needs no rotation:
  ```cron
  */2 * * * * /home/tim/coding/homelab/scripts/pihole-exporter-watchdog.sh >> /home/tim/logs/pihole-exporter-watchdog.log 2>&1
  ```

### Mounts
- `/mnt/storage` is mounted at boot via `/etc/fstab` (UUID entry with
  `defaults,nofail`). The backup HDD is *not* in fstab — the backup script
  mounts it only for the duration of a run.
