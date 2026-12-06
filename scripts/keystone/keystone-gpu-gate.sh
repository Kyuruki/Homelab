#!/bin/sh
# Keeps the caption LLM off the GPU while Jellyfin needs it, without restarting anything.
#   Jellyfin ffmpeg running          -> proxy to ollama-cpu, unload the GPU copy
#   no Jellyfin ffmpeg for IDLE_SECS -> proxy to ollama-gpu, unload the CPU copy
# Switching = rewrite ollama-proxy/target.conf + graceful nginx reload (~1 s).
# Runs in the docker:cli container with pid: host, so pgrep sees Jellyfin's ffmpeg.
# ponytail: busy = a jellyfin-ffmpeg process exists. Covers transcodes, trickplay
# and thumbnail extraction; ffprobe is excluded so library scans don't flap it.
set -u

DIR=${KEYSTONE_DIR:?set KEYSTONE_DIR to the keystone compose directory}
IDLE_SECS=${IDLE_SECS:-300}
POLL=${POLL:-15}
TARGET=$DIR/ollama-proxy/target.conf

mode() {  # current target: gpu | cpu
  case $(cat "$TARGET" 2>/dev/null) in
    *ollama-cpu*) echo cpu ;;
    *) echo gpu ;;
  esac
}

unload() {  # unload every model held by keystone-ollama-<gpu|cpu>
  docker exec "keystone-ollama-$1" sh -c \
    'ollama ps | awk "NR>1 {print \$1}" | xargs -r -n1 ollama stop' 2>/dev/null
}

switch() {  # switch cpu|gpu
  echo "$(date '+%F %T') captions -> $1"
  echo "set \$ollama ollama-$1;" > "$TARGET"
  docker exec keystone-ollama-proxy nginx -s reload
  # ponytail: fixed grace so an in-flight caption on the old backend can finish
  sleep 10
  if [ "$1" = cpu ]; then unload gpu; else unload cpu; fi
}

last_busy=$(date +%s)
while :; do
  now=$(date +%s)
  # anchored: Jellyfin's own process carries --ffmpeg=<this path> in its args
  if pgrep -f '^/usr/lib/jellyfin-ffmpeg/ffmpeg ' >/dev/null; then
    last_busy=$now
    [ "$(mode)" = gpu ] && switch cpu
  elif [ $((now - last_busy)) -ge "$IDLE_SECS" ] && [ "$(mode)" = cpu ]; then
    switch gpu
  fi
  sleep "$POLL"
done
