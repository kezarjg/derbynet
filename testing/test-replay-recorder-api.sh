#! /bin/bash
#
# Tests replay.recorder-report, replay.recorder-settings, replay-preview.php,
# and that a dead ws-server never fails a request.  Starts its own PHP built-in
# server (127.0.0.1:8782, scratch config + SQLite DB), ws-server, and a node
# listener subscribed to replay-recorder-control.  Needs php, node (with 'ws'
# under NODE_PATH), curl, jq, sqlite3.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WEBSITE="$HERE/../website"
T="${REC_TEST_DIR:-/tmp/derby-recorder-test}"
PORT=8782
WS_PORT="${REC_WS_PORT:-8793}"
WS_TRIGGER_PORT="${REC_WS_TRIGGER_PORT:-8794}"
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

rm -rf "$T"; mkdir -p "$T/config"
[ -f "$WEBSITE/inc/banner.inc" ] || sed -e 's/@BRANCH@/dev/' "$HERE/../templates/banner.inc" > "$WEBSITE/inc/banner.inc"

(cd "$WEBSITE" && DERBYNET_CONFIG_DIR="$T/config" exec php -d auto_prepend_file="$HERE/mirror-env.php" \
    -S "127.0.0.1:$PORT" -t "$WEBSITE" >"$T/php.log" 2>&1) &
PIDS+=($!)
for i in $(seq 50); do curl -s -o /dev/null "$BASE/" && break; sleep 0.1; done

JAR="$T/cookies"       # Timer
CJAR="$T/ccookies"     # RaceCoordinator
act() { curl -s -b "$JAR" -c "$JAR" "$BASE/action.php" "$@"; }
cact() { curl -s -b "$CJAR" -c "$CJAR" "$BASE/action.php" "$@"; }
curl -s -c "$JAR" -o /dev/null "$BASE/action.php?query=poll"
act --data-urlencode "action=setup.nodata" --data-urlencode "connection_string=sqlite:$T/config/derbynet.sqlite3" \
    --data-urlencode dbuser= --data-urlencode dbpass= | jq -e '.outcome.summary == "success"' >/dev/null \
    || { echo "database setup failed"; exit 1; }
DB="$T/config/derbynet.sqlite3"
setinfo() { sqlite3 "$DB" "DELETE FROM RaceInfo WHERE ItemKey='$1'; INSERT INTO RaceInfo(ItemKey, ItemValue) VALUES('$1','$2');"; }
setinfo replay-record-after 1500
setinfo replay-skipback 4000
rm -f /dev/shm/derbynet-replay/preview.jpg

# ws-server and a listener on replay-recorder-control
WS_PORT=$WS_PORT WS_TRIGGER_PORT=$WS_TRIGGER_PORT node "$HERE/../extras/websocket/ws-server.js" >"$T/ws.log" 2>&1 &
PIDS+=($!)
cat > "$T/listener.js" <<JS
const WebSocket = require('ws');
const fs = require('fs');
function connect() {
  const ws = new WebSocket('ws://127.0.0.1:$WS_PORT/derbynet/ws');
  ws.on('error', () => setTimeout(connect, 100));
  ws.on('open', () => ws.send(JSON.stringify({subscriber: 'test-listener', topics: ['replay-recorder-control']})));
  ws.on('message', (m) => { fs.appendFileSync('$T/received.txt', m.toString() + '\\n'); });
}
connect();
JS
: > "$T/received.txt"
node "$T/listener.js" >"$T/listener.log" 2>&1 &
PIDS+=($!)
for i in $(seq 50); do grep -q "subscription message" "$T/ws.log" && break; sleep 0.1; done
setinfo _websocket_url /derbynet/ws
setinfo _ws_trigger_port "$WS_TRIGGER_PORT:127.0.0.1"
last_msg() { sleep 0.5; tail -n 1 "$T/received.txt"; }

act -d action=role.login -d name=Timer -d password= | jq -e '.outcome.summary == "success"' >/dev/null
check "Timer login" $?
cact -d action=role.login -d name=RaceCoordinator -d password=doyourbest | jq -e '.outcome.summary == "success"' >/dev/null
check "RaceCoordinator login" $?
poll_msg() { curl -s -b "$CJAR" -c "$CJAR" "$BASE/action.php?query=poll.coordinator" | jq -r ".\"replay-state\".message"; }

REPORT='{"state":"ok","trouble":"","fps":119.5,"free_bytes":123456789,"cameras":[{"id":"/dev/video0","name":"ELP","kind":"usb"}],"formats":[{"width":1280,"height":720,"fps":[120,60]}],"controls":{"gain":{"min":0,"max":100,"value":10}},"settings":{"camera":"/dev/video0"},"preview":true}'

# 1. Report as Timer
out=$(act -d action=replay.recorder-report --data-urlencode "report=$REPORT")
is "$(echo "$out" | jq -r .outcome.summary)" success "report succeeds"
is "$(echo "$out" | jq -r .record_after_ms)" 1500 "response carries record_after_ms"
is "$(echo "$out" | jq -r .skipback_ms)" 4000 "response carries skipback_ms"
is "$(echo "$out" | jq -r .preview_wanted)" false "no preview wanted yet"
is "$(sqlite3 "$DB" "SELECT ItemValue FROM RaceInfo WHERE ItemKey='replay_state'")" 2 "replay_state = CONNECTED"
[ "${#REPORT}" -gt 200 ]; check "test report is longer than a RaceInfo value (200)" $?
is "$(sqlite3 "$DB" "SELECT COUNT(*) FROM RaceInfo WHERE ItemKey='replay-recorder-report'")" 0 "report is not stored in RaceInfo"
msg=$(poll_msg)
contains "$msg" "fps" "coordinator status shows fps"
contains "$msg" "GB" "coordinator status shows free space"

# 1b. Bad reports
out=$(act -d action=replay.recorder-report -d 'report=[1,2]')
is "$(echo "$out" | jq -r .outcome.summary)" failure "array report rejected"
out=$(act -d action=replay.recorder-report -d 'report=not json')
is "$(echo "$out" | jq -r .outcome.summary)" failure "non-JSON report rejected"
out=$(act -d action=replay.recorder-report)
is "$(echo "$out" | jq -r .outcome.summary)" failure "missing report rejected"
big=$(head -c 70000 /dev/zero | tr '\0' 'x')
out=$(act -d action=replay.recorder-report --data-urlencode "report={\"state\":\"ok\",\"pad\":\"$big\"}")
is "$(echo "$out" | jq -r .outcome.summary)" failure "oversized report rejected"
out=$(curl -s -d action=replay.recorder-report --data-urlencode "report=$REPORT" "$BASE/action.php")
is "$(echo "$out" | jq -r .outcome.code)" notauthorized "report without login refused"

# 2. Trouble
act -d action=replay.recorder-report --data-urlencode 'report={"state":"trouble","trouble":"camera unplugged"}' >/dev/null
is "$(sqlite3 "$DB" "SELECT ItemValue FROM RaceInfo WHERE ItemKey='replay_state'")" 3 "replay_state = TROUBLE"
contains "$(poll_msg)" "TROUBLE: camera unplugged" "coordinator sees TROUBLE"
[[ "$(poll_msg)" == TROUBLE:* ]]; check "status starts with TROUBLE:" $?

# 3. recorder-settings
out=$(act -d action=replay.recorder-settings -d 'settings={"gain":5}' -d save=0)
is "$(echo "$out" | jq -r .outcome.code)" notauthorized "recorder-settings as Timer refused"
: > "$T/received.txt"
out=$(cact -d action=replay.recorder-settings -d 'settings={"gain":5}' -d save=1)
is "$(echo "$out" | jq -r .outcome.summary)" success "recorder-settings as coordinator succeeds"
m=$(last_msg)
is "$(echo "$m" | jq -r .type)" settings "listener got type settings"
is "$(echo "$m" | jq -r .trusted)" true "message is trusted"
is "$(echo "$m" | jq -r .settings.gain)" 5 "settings forwarded"
is "$(echo "$m" | jq -r .save)" 1 "save flag forwarded"
out=$(cact -d action=replay.recorder-settings -d 'settings=[1]' -d save=0)
is "$(echo "$out" | jq -r .outcome.summary)" failure "non-object settings rejected"
: > "$T/received.txt"
cact -d action=replay.recorder-settings -d command=rescan >/dev/null
is "$(last_msg | jq -r .type)" rescan "rescan command forwarded"
out=$(cact -d action=replay.recorder-settings -d command=bogus)
is "$(echo "$out" | jq -r .outcome.summary)" failure "unknown command rejected"

# 4. Preview
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
hdr() { curl -s -D - -o /dev/null "$@"; }
is "$(code "$BASE/replay-preview.php")" 200 "preview (no file) -> 200"
h=$(hdr "$BASE/replay-preview.php")
contains "$h" "image/jpeg" "preview Content-Type image/jpeg"
contains "$(echo "$h" | tr 'A-Z' 'a-z')" "no-store" "preview is no-store"
curl -s "$BASE/replay-preview.php" | head -c 2 | od -An -tx1 | tr -d " \n" | grep -q ^ffd8; check "placeholder is a JPEG" $?
[ -z "$(echo "$h" | grep -i set-cookie)" ]; check "preview sets no session cookie" $?
out=$(act -d action=replay.recorder-report --data-urlencode "report=$REPORT")
is "$(echo "$out" | jq -r .preview_wanted)" true "after preview GET, preview_wanted true"
sqlite3 "$DB" "UPDATE RaceInfo SET ItemValue='$(( $(date +%s) - 120 ))' WHERE ItemKey='replay-preview-requested'"
out=$(act -d action=replay.recorder-report --data-urlencode "report=$REPORT")
is "$(echo "$out" | jq -r .preview_wanted)" false "preview_wanted expires after 60 s"
mkdir -p /dev/shm/derbynet-replay
head -c 5000 /dev/urandom > /dev/shm/derbynet-replay/preview.jpg
is "$(curl -s "$BASE/replay-preview.php" | wc -c)" 5000 "fresh preview.jpg is served"
touch -d '-30 seconds' /dev/shm/derbynet-replay/preview.jpg
[ "$(curl -s "$BASE/replay-preview.php" | wc -c)" -lt 1000 ]; check "stale preview.jpg gives placeholder" $?
rm -f /dev/shm/derbynet-replay/preview.jpg

# 5. Dead ws-server: requests still succeed
setinfo _ws_trigger_port "1:127.0.0.1"   # closed port
setinfo replay_state 2
setinfo replay_last_contact "$(date +%s)"
out=$(act -d action=replay.clip -d file=a.mp4 -d heat=H)
echo "$out" | jq -e . >/dev/null; check "replay.clip with dead trigger port returns valid JSON" $?
code=$(act -o /dev/null -w '%{http_code}' -d action=replay.recorder-report --data-urlencode "report=$REPORT")
is "$code" 200 "report with dead trigger port -> 200"
out=$(cact -d action=replay.recorder-settings -d 'settings={"gain":5}' -d save=0)
is "$(echo "$out" | jq -r .outcome.summary)" failure "recorder-settings reports failure cleanly"
setinfo _ws_trigger_port ""
out=$(cact -d action=replay.recorder-settings -d 'settings={"gain":5}' -d save=0)
is "$(echo "$out" | jq -r .outcome.summary)" failure "recorder-settings with no trigger port fails"
# a hung server (accepts but never reads) must not stall the request
node -e "require('net').createServer(()=>{}).listen(8795,'127.0.0.1')" &
PIDS+=($!)
sleep 0.3
setinfo _ws_trigger_port "8795:127.0.0.1"
s=$(date +%s)
out=$(cact -d action=replay.recorder-settings -d 'settings={"gain":5}' -d save=0)
e=$(date +%s)
echo "$out" | jq -e . >/dev/null; check "hung trigger server: valid JSON" $?
[ $((e-s)) -le 3 ]; check "hung trigger server does not stall" $?

echo
if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED"; exit 1; fi
