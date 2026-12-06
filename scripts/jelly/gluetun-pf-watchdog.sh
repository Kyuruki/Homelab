#!/bin/bash
# Restarts Gluetun when it has been up a while without a successful port forward.
# Some PIA servers present a cert Gluetun rejects (x509 "*.pvt.site"); Gluetun
# keeps retrying the same server forever, so the download client stays firewalled.
# A restart picks a new server; gluetun-watch then reattaches the clients.
# Runs from jelly's crontab every 5 minutes. Restarts are logged quietly; it only
# alerts via ntfy (NTFY_URL from the crontab line, NTFY_TOKEN from /srv/docker/.env)
# when it gives up after MAX_PER_HOUR restarts.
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

# Read the whole log first: `docker logs | grep -q` under pipefail fails whenever grep
# exits early on a match and docker logs gets SIGPIPE, which looked like "no forward"
# and restarted healthy Gluetuns (18 restarts on 2026-12-06).
logs=$(docker logs --since "$started" "$CONTAINER" 2>&1)
if grep -q 'port forwarded is' <<<"$logs"; then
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

reason=$(grep -i 'port forwarding' <<<"$logs" | grep -i error | tail -1 | cut -c1-200)
# ponytail: routine restarts only go to the log (gluetun-watch already announces each
# one); you're only paged when it gives up above.
echo "$(date '+%F %T') no port forward after ${age}s; restarting $CONTAINER. ${reason}"
echo "$now" >> "$STATE/restarts"
docker restart "$CONTAINER" >/dev/null
