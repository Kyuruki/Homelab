#!/bin/bash
# Every minute from root's cron: is TrueNAS SMB up and are the media mounts readable?
# Pages only after STRIKES failed runs in a row: a busy pool (big Sonarr/Radarr import
# copies) stalls SMB for 1-2 min and recovers by itself (incidents 2026-12-14/15).
# Every failure is logged locally: journalctl -t storage-check
# ponytail: STRIKES=2 (~2 min); raise to 3 if 1-2 min import stalls still page.
. "${NTFY_LIB:-/srv/docker/scripts/ntfy.sh}"
NAS=${NAS:-truenas}   # storage VM; resolves via /etc/hosts
MOUNTS=${MOUNTS:-/mnt/Storage/Storage-1 /mnt/Storage/Storage-2}
problems=()
nc -z -w 3 "$NAS" 445 2>/dev/null || problems+=("TrueNAS SMB (445) refused/unreachable")
for m in $MOUNTS; do
  timeout 5 ls "$m" >/dev/null 2>&1 || problems+=("$m hung or unreadable")
done
if ((${#problems[@]})); then
  logger -t storage-check "FAIL: ${problems[*]}"
  STRIKES=${STRIKES:-2} alert_down storage "jelly: media storage DOWN" "$(printf '%s\n' "${problems[@]}")" urgent
else
  [ -f "$STATE_DIR/storage" ] && logger -t storage-check "recovered"
  alert_up storage "jelly: media storage recovered" "SMB and mounts OK"
fi
