#!/bin/bash
# Manual update pass for the media stack: Watchtower only *reports* updates for the
# monitor-only containers (Jellyfin, the *arr apps), so they drift. Run monthly:
#   update-stack.sh           pull + recreate changed containers, then health check
#   update-stack.sh --check   health check only
#   update-stack.sh --force   update even while Jellyfin is transcoding
# Recreating Gluetun is fine: gluetun-watch reattaches qBittorrent.
# ponytail: main compose stack only; the Keystone stack is left to Watchtower.
set -uo pipefail
cd /srv/docker || exit 1
mode=${1:-}

if [ "$mode" != --check ]; then
  if [ "$mode" != --force ] && pgrep -f '^/usr/lib/jellyfin-ffmpeg/ffmpeg ' >/dev/null; then
    echo "Jellyfin is transcoding right now; rerun with --force to interrupt it."; exit 1
  fi
  before=$(docker ps --format '{{.Names}} {{.Image}}' | while read -r n i; do
             echo "$n $(docker image inspect -f '{{.Id}}' "$i" 2>/dev/null)"; done)
  docker-compose pull -q || { echo "pull failed"; exit 1; }
  docker-compose up -d 2>&1 | grep -E 'Recreat|Error' || true
  echo "updated:"
  docker ps --format '{{.Names}} {{.Image}}' | while read -r n i; do
    grep -qx "$n $(docker image inspect -f '{{.Id}}' "$i")" <<<"$before" || echo "  $n"
  done
fi

# wait (up to 3 min) for containers to settle, then report anything not running/healthy
for _ in $(seq 36); do
  docker ps -a --format '{{.Status}}' | grep -qE 'starting|Restarting|Created' || break
  sleep 5
done
bad=$(docker ps -a --format '{{.Names}}: {{.Status}}' | grep -vE ': Up' ; \
      docker ps --format '{{.Names}}: {{.Status}}' | grep -E 'unhealthy|starting')
gpu=$(docker exec jellyfin nvidia-smi -L 2>/dev/null | head -1)
port=$(docker exec gluetun cat /tmp/gluetun/forwarded_port 2>/dev/null)

echo "containers: $(docker ps -q | wc -l) running"
[ -n "$bad" ] && echo "PROBLEMS:" && echo "$bad" | sed 's/^/  /'
echo "jellyfin GPU: ${gpu:-MISSING}"
echo "VPN forwarded port: ${port:-none yet (can take a few minutes after a Gluetun restart)}"
[ -z "$bad" ] && [ -n "$gpu" ]
