#!/bin/bash
# Shared ntfy helpers. Source this from check scripts; don't run it directly.
# The token is read from /srv/docker/.env, so no secret lives in this file.

NTFY_URL=${NTFY_URL:-https://ntfy.example.com/homelab-alerts}   # real host set on the VM
NTFY_TOKEN=$(grep -E '^NTFY_TOKEN=' /srv/docker/.env | cut -d= -f2- | tr -d "\"'")
STATE_DIR=/var/tmp/homelab-alerts
mkdir -p "$STATE_DIR"

# notify TITLE PRIORITY TAGS MESSAGE
notify() {
  local auth=()
  [ -n "$NTFY_TOKEN" ] && auth=(-H "Authorization: Bearer $NTFY_TOKEN")
  curl -s -m 10 "${auth[@]}" \
    -H "Title: $1" -H "Priority: $2" -H "Tags: $3" \
    -d "$4" "$NTFY_URL" >/dev/null
}

# alert_down KEY TITLE MESSAGE [PRIORITY]
# Sends once the problem has been seen STRIKES runs in a row (default 2, i.e. ~10 min
# at a 5-minute cron), so a Gluetun restart or other blip doesn't page. Then stays
# quiet until it clears. Use STRIKES=1 alert_down ... for alerts that can't wait.
alert_down() {
  [ -f "$STATE_DIR/$1" ] && return
  local n=$(( $(cat "$STATE_DIR/$1.strikes" 2>/dev/null || echo 0) + 1 ))
  if [ "$n" -lt "${STRIKES:-2}" ]; then echo "$n" > "$STATE_DIR/$1.strikes"; return; fi
  rm -f "$STATE_DIR/$1.strikes"
  notify "$2" "${4:-high}" warning "$3"
  touch "$STATE_DIR/$1"
}

# alert_up KEY TITLE MESSAGE
# Sends once when a problem that alert_down reported has cleared.
alert_up() {
  rm -f "$STATE_DIR/$1.strikes"
  [ -f "$STATE_DIR/$1" ] || return
  rm -f "$STATE_DIR/$1"
  notify "$2" default white_check_mark "$3"
}
