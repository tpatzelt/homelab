# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository. It states the rules. The reasons and the incident history behind them are in `docs/operations.md`; the security review and its plan are in `docs/architecture-review.md`.

## Project overview

Personal homelab infrastructure-as-config: Docker Compose stacks fronted by Caddy on one host (a 2-core Celeron, so idle CPU matters). There is no application code or build step. Changes go to `compose.yaml` files, the Caddyfile and env files.

**This repo is public.** Never write the real domain, LAN IPs or any secret value into a tracked file; docs use `example.com`. The Caddyfile uses `{$DOMAIN}`, compose files interpolate `${DOMAIN}`/`${…_URL}` from their env files, and the cloudflared tunnel config lives at `/opt/dockerdata/cloudflared/config.yml` (template: `compose/cloudflared/config.yml.example`). Internal services are `<name>.dev.<domain>`, public ones `<name>.<domain>`.

## Commands and deploys

Each stack under `compose/<name>/` is started on its own, from the repo root:

```bash
docker compose -f compose/<name>/compose.yaml up -d [<service>]
docker compose -f compose/<name>/compose.yaml config
```

- Start order: `caddy` → `core` → the rest. The external networks `caddy_network`, `public_network` and `nightshift_network` must exist first; `scripts/restart-services.sh` creates them.
- `restart-services.sh` does `pull` → `down` → `up -d` per stack. Keep the pull before the down (Pi-hole is the LAN's DNS). It refuses to run unless the tree is on `main` and clean (override: `--force` or `ALLOW_DIRTY_DEPLOY=1`), and skips stacks with a gitignored `compose/<stack>/.disabled` marker.
- Short of a full redeploy, change one service at a time. Never `down` the whole `core` stack: Pi-hole is in it.
- After editing `compose/caddy/Caddyfile`, run `docker compose -f compose/caddy/compose.yaml up -d --force-recreate caddy`. `caddy reload` and `docker restart` silently keep the old file after an atomic write (every editor and Claude's Edit tool). Verify with `diff <(docker exec caddy cat /etc/caddy/Caddyfile) compose/caddy/Caddyfile`.
- Directory binds go stale too if the directory is deleted and recreated. After touching `compose/monitoring/` or `compose/core/homepage/` wholesale, check `docker exec prometheus ls /etc/prometheus` (or `homepage ls /app/config`) and force-recreate if it is empty.
- Run `./scripts/check.sh` after any compose, Caddyfile or env-template change. It validates every stack offline and also checks Caddy upstreams against compose networks, a blackbox probe per upstream, a homepage tile per route, README coverage, autorestic `LOCATIONS`, shellcheck and yamllint, plus a host-only image-drift report. CI runs it on push and PR.

## Networks and routing

- `caddy_network` — internal services behind Caddy.
- `public_network` — cloudflared, the five public sites (`annabel-rene-frontend`, `birthday-bash`, `pendel-web`, `bikes`, `reel-recipes`) and `blackbox-public`. A new public site goes here, never on `caddy_network`.
- `nightshift_network` — Caddy, `nightshift-web` (deployed from `~/nightshift`) and blackbox-exporter, nothing else. The Nightshift dashboard can spend money and has no login of its own; Caddy's `basic_auth` does not cover container-to-container calls.
- `gluetun_network` (in `arr`) — the *arr apps share gluetun's network namespace, so Caddy proxies them as `gluetun:<port>`.
- **Only Caddy is on both `caddy_network` and `public_network`**, and only Caddy and blackbox-exporter may join `nightshift_network`. `check.sh` enforces both. Prometheus is on neither public network: it reaches cloudflared's metrics and blackbox-public's probes through Caddy's unpublished `:2020` listener (`/cloudflared/metrics`, `/blackbox-public/probe`). Never use the admin API on `:2019` for that.
- Caddy routes by host matcher on a wildcard cert: `*.dev.{$DOMAIN}` internal, `*.{$DOMAIN}` public. Every block ends in a catch-all `abort`. CrowdSec runs globally and reads `/var/log/caddy/wildcard-access.log`.
- **The `*.dev` block is LAN-only by source address.** Its first `handle` aborts anything whose `remote_ip` is outside `192.168.0.0/16`, which includes every container. So a container must never call a `*.dev` name; use the container address (`http://jellyfin:8096`). The guard must stay a `handle` and stay first.
- The client address comes from `Cf-Connecting-Ip` (`client_ip_headers` + `trusted_proxies_strict`). Do not go back to `X-Forwarded-For`: visitors can set it.
- A route alone exposes nothing: `*.dev` resolves only on the LAN, and `*.<domain>` has no wildcard record. To publish a host, add the cloudflared ingress rule, a `handle` in the public block, a probe in the `blackbox-public` job, put the container on `public_network`, and run `cloudflared tunnel route dns homelab <host>`. Never route video (Jellyfin) through the tunnel (Cloudflare ToS); the free plan caps request bodies at 100 MB.

## Stacks

- **caddy** — Caddy (custom image with the Cloudflare DNS and CrowdSec modules) and crowdsec. The only stack binding host ports 80/443.
- **core** — Pi-hole, pihole-exporter, homepage (`home.dev`), dozzle and its socket proxy.
  - dozzle has no docker socket: `dozzle-socket-proxy` allows only read-only GETs, over the internal `dozzle_socket` network. Shell and actions stay off, and the Caddy `basic_auth` on its route stays. `DOCKER_GID` in `secrets/.core.env` must match `getent group docker`.
  - homepage's whole config is `compose/core/homepage/`, mounted read-only. No socket, no `env_file`, domain via `{{HOMEPAGE_VAR_DOMAIN}}`. A new Caddy route needs a tile in `services.yaml` (checked). App widgets go in one at a time with keys in `secrets/.core.env` as `HOMEPAGE_VAR_<NAME>_KEY`.
- **monitoring** — Prometheus, Grafana (`grafana.dev`), cAdvisor, node-exporter, blackbox-exporter (internal probes) and blackbox-public (public probes). Alerts are provisioned from `grafana/provisioning/alerting/`; dashboards from `grafana/dashboards/*.json`.
  - Every Caddy upstream needs a probe with the same `host:port`: in the `blackbox` job for internal services, in `blackbox-public` for anything on `public_network`.
  - node-exporter runs on the host network but listens on `172.17.0.1:9100` only. Prometheus listens on `127.0.0.1:9090` only (it takes Claude Code's OTLP pushes there).
  - Thursdays ~03:00 UTC show every service down for a moment: that is the backup, not an outage.
- **arr** and **seerr** — **parked (arr since 2026-11-21, the VPN subscription ended; seerr since 2026-12-07); do not restart.** `scripts/arr-stack.sh down|up|status` is the only switch and moves both. Jellyfin is separate and stays up.
  - Every service attached to gluetun must keep `depends_on: gluetun: condition: service_healthy`. It is anti-leak config. gluetun's control server stays on `127.0.0.1:8000`, and gluetun publishes no host ports.
  - Changing gluetun's environment means one `up -d` of the whole arr stack, then confirm the six apps answer and `scripts/vpn-egress-check.sh` passes.
- **cloudflared** — the only way in from the internet (no forwarded ports). It proxies to `https://caddy:443` so tunnelled traffic passes CrowdSec. It has no `.env`.
- **homeassistant** — `network_mode: host`, reached as `host.docker.internal:8123`. Its reverse-proxy trust lives in `/opt/dockerdata/homeassistant/.storage/http`, not YAML.
- **immich**, **jellyfin**, **navidrome**, **filebrowser**, **vaultwarden**, **utilities**, **spotisync**, **job-agent** — internal stacks on `caddy_network`. filebrowser sees all of `/mnt/storage`, with `data/photos/immich/` and `backups/` read-only. job-agent runs as uid 1000 and owns `/opt/dockerdata/job-agent`.
- **annabel-rene**, **birthday-bash**, **pendel**, **bikes**, **reel-recipes** — the public sites, on `public_network` only. Do not recreate `bikes` casually: it rebuilds its site before it listens (up to half an hour offline).
- **isponsorblocktv** — outbound only, no route or probe; paired by a one-off `run --rm isponsorblocktv --setup`.
- Outside this repo: Nightshift (`~/nightshift`, its `/coding` mount masks `homelab/secrets`) and Hermes (`~/coding/hermes-agent`).

## Secrets, data and backups

- Real env files are `secrets/*.env` (gitignored, mode 600). Each `compose/<name>/.env` is a symlink into `secrets/`; `secrets/*.env.example` are the tracked templates. A new stack needs both. The navidrome secret is `.navidrom.env` (keep the typo unless you repoint the symlink).
- Compose interpolates `env_file` values: write every `$` in a secret as `$$` (bcrypt hashes). Check with `docker exec <ctr> printenv <VAR>`.
- State lives in `/opt/dockerdata/<service>`, user data in `/mnt/storage`, backups on `/mnt/backup`.
- `/mnt/storage/data` (the `my-data` backup location) holds only irreplaceable data; re-obtainable things (`media/`, `software/`) live beside it, not in it. Layout table in README.
- **The backup system is frozen.** Do not change `autorestic/.autorestic.yml`, `autorestic/autorestic.sh`, the schedule or the backed-up paths. The checked-out tree is what root's cron runs on Thursday 03:00 UTC. An empty, unmounted `/mnt/backup` between runs is normal.
- The backup's `docker-data` hook stops every container except Pi-hole and restarts them by name, so a renamed container needs care.

## Conventions

- Service names: lowercase with hyphens.
- Persistent volumes mount absolute host paths under `/opt/dockerdata/<service>`.
- `env_file: ./.env` via the `secrets/` symlink; never hardcode a secret in `compose.yaml`.
- Pin every image (`1.2.3` or a digest), except the owner's own `ghcr.io/tpatzelt/*` images. Renovate opens the bumps. Prefer tags Renovate can order, and treat "Renovate never opened a PR for this image" as a smell.
- Keep additions minimal. Commented-out service blocks are deliberately disabled, not dead code.
