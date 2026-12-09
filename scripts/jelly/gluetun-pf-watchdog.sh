#!/bin/bash
# Restarts Gluetun when its port forward is missing, so it picks a new PIA server:
#  - never forwarded since start (some servers present a cert Gluetun rejects,
#    x509 "*.pvt.site", and it retries the same server forever), or
#  - forwarded, then lost it for LOST_MAX (a degraded server's PF API times out
#    and Gluetun clears the port; seen 2026-12-07..09 in 10-30 min bouts).
# gluetun-watch then reattaches the clients.
# Runs from jelly's crontab every 5 minutes. Restarts are logged quietly; it only
# alerts via ntfy (NTFY_URL from the crontab line, NTFY_TOKEN from /srv/docker/.env)
# when it gives up after MAX_PER_HOUR restarts.
set -uo pipefail

CONTAINER=${CONTAINER:-gluetun}
MIN_AGE=${MIN_AGE:-300}          # give a fresh start this long to forward a port
LOST_MAX=${LOST_MAX:-600}        # tolerate a mid-session loss this long (Gluetun retries itself)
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
now=$(date +%s)
if grep -q 'port forwarded is' <<<"$logs"; then
  # Forwarded at some point; Gluetun clears this file when it loses the forward.
  port=$(docker exec "$CONTAINER" cat /tmp/gluetun/forwarded_port 2>/dev/null)
  if [ -n "$port" ]; then
    rm -f "$STATE/gave-up" "$STATE/lost-since"
    exit 0
  fi
  [ -f "$STATE/lost-since" ] || echo "$now" > "$STATE/lost-since"
  lost=$(( now - $(cat "$STATE/lost-since") ))
  [ "$lost" -ge "$LOST_MAX" ] || exit 0
  why="port forward lost for ${lost}s"
else
  why="no port forward after ${age}s"
fi

# restarts in the last hour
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
echo "$(date '+%F %T') ${why}; restarting $CONTAINER. ${reason}"
echo "$now" >> "$STATE/restarts"
rm -f "$STATE/lost-since"
docker restart "$CONTAINER" >/dev/null
