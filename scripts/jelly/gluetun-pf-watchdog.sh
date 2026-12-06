#!/bin/bash
# Restarts Gluetun when it has been up a while without a successful port forward.
# Some PIA servers present a cert Gluetun rejects (x509 "*.pvt.site"); Gluetun
# keeps retrying the same server forever, so the download client stays firewalled.
# A restart picks a new server; gluetun-watch then reattaches the clients.
# Runs from jelly's crontab every 5 minutes. Alerts via ntfy (NTFY_URL from the
# crontab line, NTFY_TOKEN from /srv/docker/.env).
# ponytail: only checks for a forward since the last start, not later refresh
# failures; add a staleness check if a forward ever dies mid-session.
set -uo pipefail

CONTAINER=${CONTAINER:-gluetun}
MIN_AGE=${MIN_AGE:-300}          # give a fresh start this long to forward a port
MAX_PER_HOUR=${MAX_PER_HOUR:-3}  # loop guard if PIA forwarding is down everywhere
NTFY_URL=${NTFY_URL:-}
STATE=${STATE:-$HOME/.cache/gluetun-pf-watchdog}
mkdir -p "$STATE"

alert() {  # alert <title> <message> [priority]
  [ -n "$NTFY_URL" ] || return 0
  local token
  token=$(grep '^NTFY_TOKEN=' /srv/docker/.env 2>/dev/null | cut -d= -f2-)
  curl -s -m 10 -H "Authorization: Bearer $token" -H "Title: $1" \
       -H "Priority: ${3:-default}" -H "Tags: satellite" -d "$2" "$NTFY_URL" >/dev/null || true
}

started=$(docker inspect -f '{{.State.StartedAt}}' "$CONTAINER" 2>/dev/null) || exit 0
[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER")" = true ] || exit 0
age=$(( $(date +%s) - $(date -d "$started" +%s) ))
[ "$age" -ge "$MIN_AGE" ] || exit 0

if docker logs --since "$started" "$CONTAINER" 2>&1 | grep -q 'port forwarded is'; then
  rm -f "$STATE/gave-up"
  exit 0
fi

# restarts in the last hour
now=$(date +%s)
touch "$STATE/restarts"
recent=$(awk -v cut=$((now - 3600)) '$1 > cut' "$STATE/restarts")
echo "$recent" | sed '/^$/d' > "$STATE/restarts"
if [ "$(wc -l < "$STATE/restarts")" -ge "$MAX_PER_HOUR" ]; then
  if [ ! -f "$STATE/gave-up" ]; then
    touch "$STATE/gave-up"
    alert "jelly: VPN port forward still failing" \
          "$MAX_PER_HOUR Gluetun restarts in the last hour didn't get a forwarded port. Stopped retrying; check 'docker logs gluetun'." high
  fi
  exit 0
fi

reason=$(docker logs --since "$started" "$CONTAINER" 2>&1 | grep -i 'port forwarding' | grep -i error | tail -1 | cut -c1-200)
echo "$(date '+%F %T') no port forward after ${age}s; restarting $CONTAINER. ${reason}"
echo "$now" >> "$STATE/restarts"
docker restart "$CONTAINER" >/dev/null
alert "jelly: restarted Gluetun (no port forward)" \
      "No forwarded port ${age}s after start, so Gluetun was restarted to pick another server. ${reason:-}"
