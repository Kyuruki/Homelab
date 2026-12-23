#!/bin/bash
# Nightly copy of the jelly VM's app configs to TrueNAS. Runs from jelly's crontab.
# Keeps databases and settings; skips anything the apps rebuild on their own
# (artwork, metadata, caches, extracted subtitles, logs, downloaded models).
# On failure, pushes an ntfy alert using NTFY_TOKEN from /srv/docker/.env (same as storage-check.sh).
# ponytail: live SQLite files are copied as-is; the *arr apps' own Backups/
# folders (included) are the consistent copies to restore from if a live DB is torn.
# ponytail: alerts only on a failed run, not a missed one (cron itself not running).
set -euo pipefail

DEST=${DEST:-/mnt/Storage/Random-Stuff/Backups/jelly}
KEEP_DAYS=${KEEP_DAYS:-14}
VAULT=${VAULT:-/home/jelly/syncthing/data/obsidian-main}
MIN_NOTES=${MIN_NOTES:-1000}
NTFY_URL=${NTFY_URL:-}   # e.g. https://ntfy.example.com/homelab-storage, set in the crontab line
day=$(date +%F)

alert() {
  local token
  [ -n "$NTFY_URL" ] || return 0
  token=$(grep '^NTFY_TOKEN=' /srv/docker/.env 2>/dev/null | cut -d= -f2-) || return 0
  curl -s -m 10 -H "Authorization: Bearer $token" -H "Title: jelly: config backup FAILED" \
       -H "Tags: warning" -d "$1" "$NTFY_URL" >/dev/null || true
}
trap 'rc=$?; [ $rc -eq 0 ] || alert "backup-docker-configs.sh exited $rc at line $LINENO; see backup.log"' EXIT

mountpoint -q /mnt/Storage/Random-Stuff || { echo "Random-Stuff not mounted"; exit 1; }
mkdir -p "$DEST"

# 1) /srv/docker + ~/keystone (compose, .env, proxy). portainer/data is root-only;
#    keystone/data and ollama belong to containers and are handled below / not needed.
out="$DEST/configs-$day.tgz"
tar --warning=no-file-changed --warning=no-file-ignored \
    --exclude='*/MediaCover' --exclude='*/logs' --exclude='*/log' \
    --exclude='*/cache' --exclude='*/transcodes' --exclude='jellyfin/metadata' \
    --exclude='*/data/metadata' --exclude='*/data/subtitles' --exclude='*/data/attachments' \
    --exclude='portainer/data' --exclude='keystone/data' --exclude='keystone/ollama' \
    -czf "$out.part" -C /srv docker -C /home/jelly keystone || rc=$?
# tar exits 1 when a file changed while being read (live DBs, logs); only >1 is a real failure
[ "${rc:-0}" -le 1 ] || { rm -f "$out.part"; echo "tar failed ($rc)"; exit "$rc"; }
mv "$out.part" "$out"

# 2) Keystone's adoption identity, certs, face gallery and settings, read inside the
#    container because the files belong to its own user. Models re-download; the
#    Find Anything postgres is rebuilt by Protect's backfill.
ks="$DEST/keystone-state-$day.tgz"
docker exec keystone tar -cz -C /data --exclude=state/models config.yaml state > "$ks.part"
mv "$ks.part" "$ks"

# 3) The notes vault that Syncthing keeps on this VM (current files only, not its old versions).
#    Too few notes means a bad delete has synced here: fail and alert instead of rotating good copies out.
vault="$DEST/vault-$day.tgz"
notes=$(find "$VAULT" -name .stversions -prune -o -type f -name '*.md' -print | wc -l)
[ "$notes" -ge "$MIN_NOTES" ] || { echo "vault has only $notes notes, expected $MIN_NOTES or more"; exit 1; }
tar --warning=no-file-changed --exclude=.stversions --exclude=.stfolder --exclude='.syncthing.*.tmp' \
    -czf "$vault.part" -C "$(dirname "$VAULT")" "$(basename "$VAULT")" || vrc=$?
[ "${vrc:-0}" -le 1 ] || { rm -f "$vault.part"; echo "vault tar failed ($vrc)"; exit "$vrc"; }
mv "$vault.part" "$vault"

find "$DEST" -maxdepth 1 \( -name 'configs-*.tgz' -o -name 'keystone-state-*.tgz' -o -name 'vault-*.tgz' \) \
     -mtime +"$KEEP_DAYS" -delete
# stat, not du: du reports allocated blocks, which the SMB mount gets wrong
size() { numfmt --to=iec "$(stat -c %s "$1")"; }
echo "$(date '+%F %T') wrote $(basename "$out") ($(size "$out")), $(basename "$ks") ($(size "$ks")), $(basename "$vault") ($(size "$vault"), $notes notes)"
