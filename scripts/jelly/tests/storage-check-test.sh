#!/bin/bash
# Runs storage-check.sh against fake mounts with notify() stubbed; sends nothing real.
# Usage (on jelly, as root): storage-check-test.sh /usr/local/bin/storage-check.sh
set -u
S=$1; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/ok"; SENT="$T/sent"; : > "$SENT"
cat > "$T/lib.sh" <<L
. /srv/docker/scripts/ntfy.sh
STATE_DIR=$T/state; mkdir -p \$STATE_DIR
notify() { echo "\$1" >> $SENT; }
L
run() { NTFY_LIB=$T/lib.sh NAS=$1 MOUNTS=$2 bash "$S"; }
fail=0; check() { if [ "$(wc -l < "$SENT")" -eq "$1" ]; then echo "ok   - $2"; else echo "FAIL - $2 (sent=$(wc -l <"$SENT"))"; fail=1; fi; }
# Needs the real storage VM reachable on 445, so only the fake mounts fail.
GOOD=${NAS:-truenas}; nc -z -w 2 "$GOOD" 445 2>/dev/null || { echo "SKIP - $GOOD:445 unreachable"; exit 2; }
run $GOOD "$T/ok";            check 0 "healthy run sends nothing"
run $GOOD "$T/missing";       check 0 "1st failure: no page (strike 1)"
run $GOOD "$T/ok";            check 0 "blip clears silently, no recovery msg"
run $GOOD "$T/missing";       check 0 "new strike 1 after reset"
run $GOOD "$T/missing";       check 1 "2nd failure in a row pages"
grep -q "media storage DOWN" "$SENT" && echo "ok   - page title right" || { echo "FAIL - title"; fail=1; }
run $GOOD "$T/missing";       check 1 "3rd failure: no repeat page"
run $GOOD "$T/ok";            check 2 "recovery sends one message"
grep -q "recovered" "$SENT" && echo "ok   - recovery title right" || { echo "FAIL - recovery title"; fail=1; }
run $GOOD "$T/ok";            check 2 "healthy again: nothing more"
run 192.0.2.1 "$T/ok"; run 192.0.2.1 "$T/ok"; check 3 "SMB port unreachable twice pages"
journalctl -t storage-check --since "-2min" --no-pager | grep -q FAIL && echo "ok   - failures logged to journal" || { echo "FAIL - not logged"; fail=1; }
exit $fail
