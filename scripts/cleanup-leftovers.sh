#!/usr/bin/env bash
#
# One-off cleanup after the architecture review (docs/architecture-review.md,
# "Left for Tim"): deletes the root-owned data of removed services and the
# Docker images and build cache nothing uses any more.
#
#   sudo scripts/cleanup-leftovers.sh            # shows what it would delete, asks once
#   sudo scripts/cleanup-leftovers.sh --yes      # no question
#
# Data directories: removed only if no container (running or stopped) mounts
# them. The Orca exclude in autorestic/.autorestic.yml then points at nothing,
# which is harmless; the backup config stays untouched (it is frozen).
#
# Images: removes dangling images, and registry images whose repository has a
# different tag in use by some container (old versions left by upgrades; they
# can be pulled again). Images that only exist locally (built here, such as
# android-emu or identra-*) are listed, never removed: they cannot be pulled
# back. Also prunes the build cache older than a week.

set -euo pipefail

YES=0
for arg in "$@"; do
  case "$arg" in
    --yes|-y) YES=1 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

[[ "$(id -u)" -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }

PATHS=(
  /opt/dockerdata/orca
  /opt/dockerdata/heimdall
  /opt/dockerdata/beszel_data
  /opt/dockerdata/beszel_agent_data
  /opt/dockerdata/caddy/goaccess
  /opt/dockerdata/caddy/geoip
  /mnt/storage/.beszel
)

# Every bind-mount source of every container, running or not.
mapfile -t MOUNTS < <(docker ps -aq | xargs -r docker inspect -f '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' | sed '/^$/d' | sort -u)

mounted_under() {
  local p="$1" m
  for m in "${MOUNTS[@]}"; do
    [[ "$m" == "$p" || "$m" == "$p"/* ]] && { echo "$m"; return 0; }
  done
  return 1
}

DELETE=()
echo "== data of removed services"
for p in "${PATHS[@]}"; do
  if [[ ! -e "$p" ]]; then
    echo "   gone      $p"
  elif m="$(mounted_under "$p")"; then
    echo "   KEEP      $p  (a container mounts $m)"
  else
    echo "   delete    $p  ($(du -sh "$p" 2>/dev/null | cut -f1))"
    DELETE+=("$p")
  fi
done

echo
echo "== images"
# Repositories (without tag) that some container uses, by image ID -> repo tags.
mapfile -t USED_IDS < <(docker ps -aq | xargs -r docker inspect -f '{{.Image}}' | sort -u)
declare -A USED_REPO=()
for id in "${USED_IDS[@]}"; do
  while read -r rt; do
    [[ -n "$rt" ]] && USED_REPO["${rt%:*}"]=1
  done < <(docker image inspect -f '{{range .RepoTags}}{{.}}{{"\n"}}{{end}}' "$id" 2>/dev/null)
done

OLD_IMAGES=()
LOCAL_ONLY=()
while read -r id ref; do
  # Skip anything a container uses.
  grep -q "^sha256:${id}" < <(printf '%s\n' "${USED_IDS[@]}") && continue
  repo="${ref%:*}"
  digests="$(docker image inspect -f '{{len .RepoDigests}}' "$ref" 2>/dev/null || echo 0)"
  if [[ "$digests" -eq 0 ]]; then
    LOCAL_ONLY+=("$ref")
  elif [[ -n "${USED_REPO[$repo]:-}" ]]; then
    OLD_IMAGES+=("$ref")
  fi
done < <(docker images --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}}' | sed 's/^sha256://' | grep -v '<none>')

dangling="$(docker images -qf dangling=true | wc -l)"
echo "   dangling images: ${dangling}"
echo "   old versions of images in use (re-pullable):"
for r in "${OLD_IMAGES[@]}"; do echo "      $r"; done
echo "   kept, local builds with no registry copy (remove by hand if unwanted):"
for r in "${LOCAL_ONLY[@]}"; do echo "      $r"; done
echo "   unused registry images of other repositories are kept too"
echo "   (for example the parked arr stack's images)."
echo
docker system df

if [[ "$YES" -ne 1 ]]; then
  echo
  read -r -p "Delete the paths marked 'delete', the old image versions, dangling images and week-old build cache? [y/N] " ans
  [[ "$ans" == y || "$ans" == Y ]] || { echo "nothing deleted"; exit 0; }
fi

for p in "${DELETE[@]}"; do
  echo "==> rm -rf $p"
  rm -rf --one-file-system -- "$p"
done
for r in "${OLD_IMAGES[@]}"; do
  docker image rm "$r" >/dev/null && echo "==> removed image $r" || echo "   could not remove $r"
done
docker image prune -f >/dev/null && echo "==> pruned dangling images"
docker builder prune -f --filter until=168h | tail -1

echo
docker system df
echo "==> done"
