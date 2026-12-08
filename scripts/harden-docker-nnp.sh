#!/usr/bin/env bash
#
# Architecture review 3.5: set no-new-privileges as the Docker daemon default,
# so no process in any container can gain privileges through setuid binaries
# or file capabilities.
#
#   sudo scripts/harden-docker-nnp.sh             # apply, redeploy, verify
#   sudo scripts/harden-docker-nnp.sh --rollback  # restore the previous daemon.json
#
# What it does, in order:
#   1. Refuses during the Thursday backup window, while a Nightshift task runs,
#      or if the Pi-hole opt-out is missing from compose/core/compose.yaml.
#   2. Backs up /etc/docker/daemon.json, adds "no-new-privileges": true and
#      validates the result with `dockerd --validate`.
#   3. Restarts dockerd. Every container stops and comes back by its restart
#      policy (rs-test has none and stays stopped).
#   4. Recreates everything, because the setting only reaches containers
#      created after it (tested: a daemon or container restart is not enough):
#      scripts/restart-services.sh for this repo (it also pulls, so the six
#      containers on older images catch up; bikes is offline while it
#      rebuilds), then Nightshift and Hermes without rebuilding.
#   5. Checks NoNewPrivs in every running container, Pi-hole DNS, and that
#      every container that ran before runs again.
#
# Pi-hole is the one exception: pihole-FTL runs as the pihole user and gets
# its right to bind port 53 from file capabilities, which no-new-privileges
# strips. Its service sets `no-new-privileges:false`.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OWNER="${SUDO_USER:-tim}"
OWNER_HOME="$(getent passwd "$OWNER" | cut -d: -f6)"
DAEMON_JSON=/etc/docker/daemon.json
NIGHTSHIFT_DIR="$OWNER_HOME/nightshift"
HERMES_DIR="$OWNER_HOME/coding/hermes-agent"
STAMP="$(date +%Y%m%d-%H%M%S)"

[[ "$(id -u)" -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }

wait_for_docker() {
  for _ in $(seq 60); do docker info >/dev/null 2>&1 && return 0; sleep 2; done
  echo "dockerd did not come back; see: journalctl -u docker -n 50" >&2
  exit 1
}

if [[ "${1:-}" == "--rollback" ]]; then
  last="$(find "$(dirname "$DAEMON_JSON")" -maxdepth 1 -name 'daemon.json.bak-nnp-*' | sort | tail -1)"
  [[ -n "$last" ]] || { echo "no $DAEMON_JSON.bak-nnp-* backup found" >&2; exit 1; }
  echo "==> restoring $last"
  cp -a "$last" "$DAEMON_JSON"
  systemctl restart docker
  wait_for_docker
  echo "==> daemon default removed. Containers created meanwhile keep"
  echo "    no-new-privileges until recreated: run scripts/restart-services.sh"
  exit 0
fi
[[ $# -eq 0 ]] || { echo "usage: $0 [--rollback]" >&2; exit 2; }

# --- 1. guards -------------------------------------------------------------
dow=$(date -u +%u); hm=$(date -u +%H%M)
if [[ "$dow" == 4 && "$hm" -ge 0230 && "$hm" -lt 0700 ]]; then
  echo "weekly backup window (Thu 02:30-07:00 UTC), try later" >&2; exit 1
fi
# Match process names, not any command line that mentions them (a shell
# waiting on the backup would otherwise count as the backup).
if pgrep -x restic >/dev/null || pgrep -x autorestic >/dev/null ||
   pgrep -f '^(/usr)?(/bin/)?(ba)?sh [^ ]*autorestic\.sh' >/dev/null; then
  echo "a backup/restic job is running, try later" >&2; exit 1
fi
if ! grep -q 'no-new-privileges:false' < <(sed -n '/^  pihole:/,/^  [a-z]/p' "$REPO_ROOT/compose/core/compose.yaml"); then
  echo "compose/core/compose.yaml has no Pi-hole opt-out; check out a main that has it" >&2
  exit 1
fi
if [[ -f "$NIGHTSHIFT_DIR/data/state/state.json" ]] &&
   ! python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])).get("current_task") is not None)' \
       "$NIGHTSHIFT_DIR/data/state/state.json"; then
  echo "a Nightshift task is running; recreating its containers would kill it. Try later." >&2
  exit 1
fi
# restart-services.sh has its own clean-main guard; check it up front so the
# daemon is not restarted for nothing.
branch="$(sudo -u "$OWNER" git -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD)"
dirty="$(sudo -u "$OWNER" git -C "$REPO_ROOT" status --porcelain --untracked-files=no)"
if [[ "$branch" != main || -n "$dirty" ]]; then
  echo "$REPO_ROOT must be on a clean main (it is on '$branch'); restart-services.sh would refuse" >&2
  exit 1
fi
image="$(sed -n '/^  pihole:/,/^  [a-z]/p' "$REPO_ROOT/compose/core/compose.yaml" | awk '/image:/{print $2; exit}')"
docker image inspect "$image" >/dev/null 2>&1 || {
  echo "Pi-hole image $image is not local; pull it first (DNS must not depend on itself)" >&2; exit 1; }

BEFORE="/var/tmp/nnp-running-before-$STAMP.txt"
docker ps --format '{{.Names}}' | sort > "$BEFORE"
echo "==> $(wc -l < "$BEFORE") containers running, list in $BEFORE"

# --- 2. daemon.json ----------------------------------------------------------
NEW="$(mktemp)"
if [[ -f "$DAEMON_JSON" ]]; then
  cp -a "$DAEMON_JSON" "$DAEMON_JSON.bak-nnp-$STAMP"
  echo "==> backup: $DAEMON_JSON.bak-nnp-$STAMP"
fi
python3 - "$DAEMON_JSON" "$NEW" <<'EOF'
import json, os, sys
src, dst = sys.argv[1], sys.argv[2]
cfg = json.load(open(src)) if os.path.exists(src) else {}
cfg["no-new-privileges"] = True
json.dump(cfg, open(dst, "w"), indent=2)
open(dst, "a").write("\n")
EOF
dockerd --validate --config-file "$NEW"
install -m 644 "$NEW" "$DAEMON_JSON"
rm -f "$NEW"
echo "==> $DAEMON_JSON now:"; cat "$DAEMON_JSON"

# --- 3. daemon restart --------------------------------------------------------
echo "==> restarting dockerd (every container restarts)"
systemctl restart docker
wait_for_docker
sleep 15

# --- 4. recreate --------------------------------------------------------------
echo "==> scripts/restart-services.sh (pull, down, up per stack; takes a while)"
sudo -u "$OWNER" -H bash -c "cd '$REPO_ROOT' && ./scripts/restart-services.sh"
for f in "$NIGHTSHIFT_DIR/compose.yaml" "$HERMES_DIR/docker-compose.yml"; do
  [[ -f "$f" ]] || continue
  echo "==> recreating $(dirname "$f")"
  sudo -u "$OWNER" -H docker compose -f "$f" up -d --force-recreate --no-build
done

# --- 5. verify ---------------------------------------------------------------
echo "==> waiting 60 s for containers to settle"
sleep 60
echo
echo "== NoNewPrivs per running container (expected: 1, Pi-hole 0)"
fail=0
while read -r name; do
  pid="$(docker inspect -f '{{.State.Pid}}' "$name")"
  nnp="$(awk '/^NoNewPrivs/{print $2}' "/proc/$pid/status" 2>/dev/null || echo '?')"
  if [[ "$name" == pihole ]]; then
    [[ "$nnp" == 0 ]] || { echo "   pihole: NoNewPrivs=$nnp (opt-out not applied)"; fail=1; }
  elif [[ "$nnp" != 1 ]]; then
    echo "   $name: NoNewPrivs=$nnp (not recreated? docker compose up -d --force-recreate)"
    fail=1
  fi
done < <(docker ps --format '{{.Names}}' | sort)
[[ "$fail" -eq 0 ]] && echo "   all as expected"

echo
echo "== containers that ran before and do not run now"
missing="$(comm -23 "$BEFORE" <(docker ps --format '{{.Names}}' | sort) || true)"
if [[ -n "$missing" ]]; then
  while read -r m; do echo "   $m"; done <<< "$missing"
  echo "   (rs-test is a manual test container with no restart policy; others need a look:"
  echo "    docker logs <name>)"
else
  echo "   none"
fi

echo
echo "== unhealthy or restarting"
docker ps --format '{{.Names}} {{.Status}}' | grep -E 'unhealthy|Restarting' | sed 's/^/   /' || echo "   none"

echo
echo "== Pi-hole DNS"
if grep -q . < <(dig @127.0.0.1 +short +time=3 +tries=2 example.com); then
  echo "   answers"
else
  echo "   NO ANSWER: check 'docker logs pihole'. Roll back with: sudo $0 --rollback"
  fail=1
fi

echo
if [[ "$fail" -eq 0 ]]; then
  echo "==> done. Tick 3.5 in docs/architecture-review.md."
else
  echo "==> done with problems (above). Roll back with: sudo $0 --rollback"
  exit 1
fi
