#! /bin/bash
#
# Tests replay.clip, send_replay_PLAY_CLIP and video.php.  Starts its own PHP
# built-in server (127.0.0.1:8781, scratch config + SQLite DB), ws-server, and a
# node listener subscribed to the replay-commands topic.  Needs php, node
# (with 'ws' under NODE_PATH), curl, jq, sqlite3.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WEBSITE="$HERE/../website"
T="${CLIP_TEST_DIR:-/tmp/derby-clip-test}"
PORT=8781
WS_PORT="${CLIP_WS_PORT:-8791}"
WS_TRIGGER_PORT="${CLIP_WS_TRIGGER_PORT:-8792}"
BASE="http://127.0.0.1:$PORT"
export NODE_PATH="${NODE_PATH:-/usr/share/nodejs}"
PIDS=()
FAILS=0

cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT

check() {  # description, condition result (0 = pass)
    if [ "$2" -eq 0 ]; then echo "ok   - $1"; else echo "FAIL - $1"; FAILS=$((FAILS+1)); fi
}
is() { [ "$1" = "$2" ]; check "$3 (got '$1')" $?; }
contains() { case "$1" in *"$2"*) check "$3" 0;; *) echo "       got: $1"; check "$3" 1;; esac; }

rm -rf "$T"; mkdir -p "$T/config" "$T/videos"
[ -f "$WEBSITE/inc/banner.inc" ] || sed -e 's/@BRANCH@/dev/' "$HERE/../templates/banner.inc" > "$WEBSITE/inc/banner.inc"
head -c 1000 /dev/urandom > "$T/videos/a.mp4"
echo secret > "$T/secret.mp4"

(cd "$WEBSITE" && DERBYNET_CONFIG_DIR="$T/config" exec php -d auto_prepend_file="$HERE/mirror-env.php" \
    -S "127.0.0.1:$PORT" -t "$WEBSITE" >"$T/php.log" 2>&1) &
PIDS+=($!)
for i in $(seq 50); do curl -s -o /dev/null "$BASE/" && break; sleep 0.1; done

JAR="$T/cookies"
act() { curl -s -b "$JAR" -c "$JAR" "$BASE/action.php" "$@"; }
curl -s -c "$JAR" -o /dev/null "$BASE/action.php?query=poll"
act --data-urlencode "action=setup.nodata" --data-urlencode "connection_string=sqlite:$T/config/derbynet.sqlite3" \
    --data-urlencode dbuser= --data-urlencode dbpass= | jq -e '.outcome.summary == "success"' >/dev/null \
    || { echo "database setup failed"; exit 1; }
DB="$T/config/derbynet.sqlite3"
setinfo() { sqlite3 "$DB" "DELETE FROM RaceInfo WHERE ItemKey='$1'; INSERT INTO RaceInfo(ItemKey, ItemValue) VALUES('$1','$2');"; }
setinfo video-directory "$T/videos"
setinfo replay-num-showings 2
setinfo replay-rate 50

# ws-server and a listener
WS_PORT=$WS_PORT WS_TRIGGER_PORT=$WS_TRIGGER_PORT node "$HERE/../extras/websocket/ws-server.js" >"$T/ws.log" 2>&1 &
PIDS+=($!)
cat > "$T/listener.js" <<JS
const WebSocket = require('ws');
const fs = require('fs');
// ws-server may not be listening yet; keep trying.
function connect() {
  const ws = new WebSocket('ws://127.0.0.1:$WS_PORT/derbynet/ws');
  ws.on('error', () => setTimeout(connect, 100));
  ws.on('open', () => ws.send(JSON.stringify({subscriber: 'test-listener', topics: ['replay-commands']})));
  ws.on('message', (m) => { const j = JSON.parse(m.toString()); if (j.cmd) fs.appendFileSync('$T/received.txt', j.cmd + '\\n'); });
}
connect();
JS
: > "$T/received.txt"
node "$T/listener.js" >"$T/listener.log" 2>&1 &
PIDS+=($!)
for i in $(seq 50); do grep -q "subscription message" "$T/ws.log" && break; sleep 0.1; done
setinfo _websocket_url /derbynet/ws
setinfo _ws_trigger_port "$WS_TRIGGER_PORT:127.0.0.1"

# A replay display registers (no authentication), so the replay counts as connected.
connect_replay() { curl -s -o /dev/null -d action=replay.message -d status=0 "$BASE/action.php"; }
last_cmd() { sleep 0.5; tail -n 1 "$T/received.txt"; }

# 1. Not authorized without login
out=$(curl -s -d action=replay.clip -d file=a.mp4 -d heat=H -d fps=120 -d duration_ms=5000 "$BASE/action.php")
is "$(echo "$out" | jq -r .outcome.code)" notauthorized "replay.clip without login is refused"

# 2. As Timer
act -d action=role.login -d name=Timer -d password= | jq -e '.outcome.summary == "success"' >/dev/null
check "Timer login" $?
connect_replay
out=$(act -d action=replay.clip -d file=a.mp4 -d heat=H -d fps=120 -d duration_ms=5000)
is "$(echo "$out" | jq -r .outcome.summary)" success "replay.clip a.mp4 succeeds"
contains "$(echo "$out" | jq -r .url)" "video.php/a.mp4" "response url names video.php/a.mp4"
cmd=$(last_cmd)
contains "$cmd" "PLAY_CLIP video.php/a.mp4?t=" "listener received PLAY_CLIP for a.mp4"
contains "$cmd" " 2 50" "PLAY_CLIP carries showings and rate"

is "$(echo "$out" | jq -r .sent)" true "replay connected with trigger port -> sent true"

# 2b. Nothing connected, no trigger port: success with url, but sent false
setinfo _ws_trigger_port ""
setinfo replay_state 1
setinfo replay_last_contact 0
out=$(act -d action=replay.clip -d file=a.mp4 -d heat=H)
is "$(echo "$out" | jq -r .outcome.summary)" success "replay not connected: still success"
is "$(echo "$out" | jq -r .sent)" false "replay not connected, no trigger port -> sent false"
contains "$(echo "$out" | jq -r .url)" "video.php/a.mp4" "replay not connected: url still returned"
setinfo _ws_trigger_port "$WS_TRIGGER_PORT:127.0.0.1"
connect_replay

# 3. Bad names
for bad in '../x.mp4' 'sub/a.mp4' '..' 'a.mp4%00' 'nothere.mp4' 'a.txt' ''; do
    out=$(act -d action=replay.clip --data-urlencode "file=$bad")
    is "$(echo "$out" | jq -r .outcome.summary)" failure "replay.clip file='$bad' fails"
done
out=$(act -d action=replay.clip --data-urlencode "file=../secret.mp4")
is "$(echo "$out" | jq -r .outcome.summary)" failure "replay.clip ../secret.mp4 fails"
out=$(act -d action=replay.clip)
is "$(echo "$out" | jq -r .outcome.summary)" failure "replay.clip with no file fails"

# 4. 60 fps selection
head -c 500 /dev/urandom > "$T/videos/a_60fps.mp4"
connect_replay; setinfo replay-rate 50
act -d action=replay.clip -d file=a.mp4 -d heat=H >/dev/null
contains "$(last_cmd)" "PLAY_CLIP video.php/a_60fps.mp4?t=" "rate 50 with copy present -> a_60fps.mp4"
setinfo replay-rate 25
act -d action=replay.clip -d file=a.mp4 -d heat=H >/dev/null
contains "$(last_cmd)" "PLAY_CLIP video.php/a.mp4?t=" "rate 25 -> a.mp4"
rm "$T/videos/a_60fps.mp4"
setinfo replay-rate 50
act -d action=replay.clip -d file=a.mp4 -d heat=H >/dev/null
contains "$(last_cmd)" "PLAY_CLIP video.php/a.mp4?t=" "rate 50 without copy -> a.mp4"

# 5. Trouble no longer drops commands when the trigger port is set
setinfo replay_state 3
setinfo replay_trouble "something broke"
before=$(wc -l < "$T/received.txt")
act -d action=replay.clip -d file=a.mp4 -d heat=H >/dev/null
sleep 0.5
after=$(wc -l < "$T/received.txt")
[ "$after" -gt "$before" ]; check "command still sent in REPLAY_TROUBLE" $?
connect_replay

# 6. video.php
hdr() { curl -s -D - -o /dev/null "$@"; }
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
V="$BASE/video.php"
is "$(code $V/a.mp4)" 200 "video.php/a.mp4 -> 200"
h=$(hdr $V/a.mp4)
contains "$h" "video/mp4" "Content-Type video/mp4"
contains "$(echo "$h" | tr 'A-Z' 'a-z')" "accept-ranges: bytes" "Accept-Ranges: bytes"
is "$(curl -s $V/a.mp4 | wc -c)" 1000 "full body is 1000 bytes"
cmp <(curl -s $V/a.mp4) "$T/videos/a.mp4"; check "full body matches file" $?
is "$(code -r 0-99 $V/a.mp4)" 206 "range 0-99 -> 206"
is "$(curl -s -r 0-99 $V/a.mp4 | wc -c)" 100 "range 0-99 gives 100 bytes"
contains "$(hdr -r 0-99 $V/a.mp4)" "ontent-Range: bytes 0-99/1000" "Content-Range header"
cmp <(curl -s -r 100-199 $V/a.mp4) <(tail -c +101 "$T/videos/a.mp4" | head -c 100); check "range 100-199 content correct" $?
is "$(curl -s -r 900- $V/a.mp4 | wc -c)" 100 "open-ended range 900- gives 100 bytes"
is "$(curl -s -r -50 $V/a.mp4 | wc -c)" 50 "suffix range -50 gives 50 bytes"
is "$(curl -s -r 0-5000 $V/a.mp4 | wc -c)" 1000 "end beyond EOF is clamped"
is "$(code -r 2000-3000 $V/a.mp4)" 416 "range past EOF -> 416"
contains "$(hdr -r 2000-3000 $V/a.mp4)" "bytes */1000" "416 carries Content-Range: bytes */1000"
is "$(code -H 'Range: bytes=0-1,5-9' $V/a.mp4)" 200 "multi-range -> full 200"
is "$(code -H 'Range: bytes=abc' $V/a.mp4)" 200 "malformed range -> 200"
is "$(code -H 'Range: bytes=9-3' $V/a.mp4)" 416 "inverted range -> 416"
is "$(code $V/b.mp4)" 404 "video.php/b.mp4 -> 404"
is "$(code --path-as-is "$V/../secret.mp4")" 404 "video.php/../secret.mp4 -> 404"
is "$(code --path-as-is "$V/%2e%2e/secret.mp4")" 404 "video.php/%2e%2e/secret.mp4 -> 404"
is "$(code --path-as-is "$V/%2e%2e%2fsecret.mp4")" 404 "video.php/..%2fsecret.mp4 -> 404"
is "$(code "$V/a.mp4%00.mp4")" 404 "NUL in name -> 404"
echo hi > "$T/videos/a.txt"
is "$(code $V/a.txt)" 404 "non-mp4 -> 404"
is "$(code $V)" 404 "no file -> 404"

echo
if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED"; exit 1; fi
