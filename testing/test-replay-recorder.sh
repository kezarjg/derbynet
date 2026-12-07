#! /bin/bash
#
# End-to-end test of the replay recorder add-on (extras/replay-recorder) on the
# build machine: no camera, no VAAPI.  Starts a PHP built-in server
# (127.0.0.1:8783, scratch config + SQLite DB), ws-server, a node listener on
# replay-commands, and the recorder with a test-pattern source and the software
# encoder.  Drives one heat through timer-message and checks the clip, its
# 60 fps copy, and the PLAY_CLIP the displays get.  Needs php, node (with 'ws'
# under NODE_PATH), python3 with websockets, ffmpeg/ffprobe, curl, jq, sqlite3, awk.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WEBSITE="$(cd "$HERE/../website" && pwd)"
RECORDER="$HERE/../extras/replay-recorder"
T="${E2E_TEST_DIR:-/tmp/derby-recorder-e2e}"
SHM="${E2E_SHM_DIR:-/dev/shm/derby-recorder-e2e}"
PORT=8783
WS_PORT="${E2E_WS_PORT:-8796}"
WS_TRIGGER_PORT="${E2E_WS_TRIGGER_PORT:-8797}"
BASE="http://127.0.0.1:$PORT"
export NODE_PATH="${NODE_PATH:-/usr/share/nodejs}"
PIDS=()
FAILS=0

cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$SHM"; }
trap cleanup EXIT

check() {  # description, condition result (0 = pass)
    if [ "$2" -eq 0 ]; then echo "ok   - $1"; else echo "FAIL - $1"; FAILS=$((FAILS+1)); fi
}
is() { [ "$1" = "$2" ]; check "$3 (got '$1')" $?; }
contains() { case "$1" in *"$2"*) check "$3" 0;; *) echo "       got: $1"; check "$3" 1;; esac; }
finish() {
    echo
    if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; exit 0; fi
    echo "$FAILS FAILED"
    echo "--- recorder log (tail) ---"; tail -n 30 "$T/recorder.log" 2>/dev/null
    exit 1
}

rm -rf "$T" "$SHM"; mkdir -p "$T/config" "$T/videos" "$T/state"
[ -f "$WEBSITE/inc/banner.inc" ] || sed -e 's/@BRANCH@/dev/' "$HERE/../templates/banner.inc" > "$WEBSITE/inc/banner.inc"

(cd "$WEBSITE" && DERBYNET_CONFIG_DIR="$T/config" exec php -d auto_prepend_file="$HERE/mirror-env.php" \
    -S "127.0.0.1:$PORT" -t "$WEBSITE" >"$T/php.log" 2>&1) &
PIDS+=($!)
for i in $(seq 50); do curl -s -o /dev/null "$BASE/" && break; sleep 0.1; done

JAR="$T/cookies"       # RaceCoordinator
TJAR="$T/tcookies"     # Timer
act() { curl -s -b "$JAR" -c "$JAR" "$BASE/action.php" "$@"; }
tact() { curl -s -b "$TJAR" -c "$TJAR" "$BASE/action.php" "$@"; }
curl -s -c "$JAR" -o /dev/null "$BASE/action.php?query=poll"
act --data-urlencode "action=setup.nodata" --data-urlencode "connection_string=sqlite:$T/config/derbynet.sqlite3" \
    --data-urlencode dbuser= --data-urlencode dbpass= | jq -e '.outcome.summary == "success"' >/dev/null \
    || { echo "database setup failed"; exit 1; }
DB="$T/config/derbynet.sqlite3"
info() { sqlite3 -cmd ".timeout 5000" "$DB" "SELECT ItemValue FROM RaceInfo WHERE ItemKey='$1'"; }
setinfo() { sqlite3 -cmd ".timeout 5000" "$DB" "DELETE FROM RaceInfo WHERE ItemKey='$1'; INSERT INTO RaceInfo(ItemKey, ItemValue) VALUES('$1','$2');"; }
setinfo video-directory "$T/videos"
setinfo replay-skipback 4000
setinfo replay-record-after 1000
setinfo replay-num-showings 2
setinfo replay-rate 50

# A round of four racers.
act -d action=role.login -d name=RaceCoordinator -d password=doyourbest | jq -e '.outcome.summary == "success"' >/dev/null
check "RaceCoordinator login" $?
act -d action=settings.write -d unused-lane-mask=0 -d n-lanes=4 | jq -e '.outcome.summary == "success"' >/dev/null
act -d action=racer.fake -d ngroups=1 -d racers_per_group=4 -d check_in=1 | jq -e '.outcome.summary == "success"' >/dev/null
check "fake racers" $?
act -d action=schedule.generate -d roundid=1 | jq -e '.outcome.summary == "success"' >/dev/null
check "schedule generated" $?

# ws-server and a listener on replay-commands
WS_PORT=$WS_PORT WS_TRIGGER_PORT=$WS_TRIGGER_PORT node "$HERE/../extras/websocket/ws-server.js" >"$T/ws.log" 2>&1 &
PIDS+=($!)
cat > "$T/listener.js" <<JS
const WebSocket = require('ws');
const fs = require('fs');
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

# The recorder
cat > "$T/derbynet-replay.conf" <<CONF
server_url = $BASE
timer_user = Timer
timer_password =
website_dir = $WEBSITE
config_dir = $T/config
state_dir = $T/state
shm_dir = $SHM
ws_url = ws://127.0.0.1:$WS_PORT/derbynet/ws
ws_trigger = $WS_TRIGGER_PORT:127.0.0.1
CONF
echo '{"source": {"kind": "test"}, "encoder": "software"}' > "$T/state/camera.json"
"$RECORDER/derbynet-replay" --config "$T/derbynet-replay.conf" >"$T/recorder.log" 2>&1 &
RECPID=$!
PIDS+=($RECPID)
rstatus() { "$RECORDER/derbynet-replay" --config "$T/derbynet-replay.conf" --status 2>/dev/null | jq -r "$1"; }

for i in $(seq 200); do [ "$(info replay_state)" = 2 ] && break; sleep 0.1; done
is "$(info replay_state)" 2 "recorder report makes replay_state CONNECTED"
is "$(info _websocket_url)" /derbynet/ws "RaceInfo _websocket_url"
is "$(info _ws_trigger_port)" "$WS_TRIGGER_PORT:127.0.0.1" "RaceInfo _ws_trigger_port"
is "$(info replay-clip-mode)" 1 "RaceInfo replay-clip-mode"
status=$("$RECORDER/derbynet-replay" --config "$T/derbynet-replay.conf" --status)
is "$(echo "$status" | jq -r .state)" ok "--status prints the last report"
ffpid=$(pgrep -f -- "$SHM/segments/seg" | head -1)
is "$(ps -o ni= -p "${ffpid:-1}" | tr -d ' ')" 5 "capture ffmpeg runs at niceness 5"
for i in $(seq 50); do grep -q "subscription message from replay-recorder" "$T/ws.log" && break; sleep 0.1; done
grep -q "subscription message from replay-recorder" "$T/ws.log"; check "recorder subscribed to ws-server" $?

# Racing on, now that the recorder is listening: it gets START for heat 1.
act -d action=heat.select -d roundid=1 -d now_racing=1 | jq -e '.outcome.summary == "success"' >/dev/null
check "now racing" $?
sleep 3    # let the buffer fill past the pre-roll

# One heat
tact -d action=role.login -d name=Timer -d password= | jq -e '.outcome.summary == "success"' >/dev/null
check "Timer login" $?
tact -d action=timer-message -d message=HELLO >/dev/null
tact -d action=timer-message -d message=IDENTIFIED -d nlanes=4 >/dev/null
RACE=2.5
tact -d action=timer-message -d message=STARTED | grep -q success
check "STARTED" $?
sleep $RACE
tact -d action=timer-message -d message=FINISHED -d lane1=2.1 -d lane2=2.2 -d lane3=2.3 -d lane4=2.4 | grep -q success
check "FINISHED" $?
finished=$(date +%s.%N)

clip=""
for i in $(seq 50); do
    clip=$(cd "$T/videos" && ls -- *_60fps.mp4 2>/dev/null | head -1)
    [ -n "$clip" ] && grep -q "PLAY_CLIP" "$T/received.txt" && break
    sleep 0.1
done
elapsed=$(awk "BEGIN{printf \"%.2f\", $(date +%s.%N) - $finished}")
[ -n "$clip" ]; check "60 fps copy appeared" $?
awk "BEGIN{exit !($elapsed <= 5)}"; check "clip ready within 5 s (${elapsed}s)" $?
orig="${clip%_60fps.mp4}.mp4"
[ -f "$T/videos/$orig" ]; check "normal-speed clip $orig exists" $?
contains "$orig" "_Round1_Heat01_" "clip named after the heat"
cmd=$(grep PLAY_CLIP "$T/received.txt" | tail -n 1)
contains "$cmd" "PLAY_CLIP video.php/$(jq -rn --arg s "$clip" '$s|@uri')?t=" "PLAY_CLIP carries the 60 fps copy's url"
contains "$cmd" " 2 50" "PLAY_CLIP carries showings and rate"
dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$T/videos/$orig")
awk "BEGIN{exit !(${dur:-0} >= $RACE + 1)}"; check "clip duration $dur >= race time + 1 s" $?
dur60=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$T/videos/$clip")
awk "BEGIN{exit !(${dur60:-0} >= $RACE + 1)}"; check "60 fps copy duration $dur60 >= race time + 1 s" $?
[ "$(grep -c PLAY_CLIP "$T/received.txt")" = 1 ]; check "exactly one PLAY_CLIP" $?
is "$(info replay_state)" 2 "replay still CONNECTED after the clip"

# Restart the recorder mid-run (as systemctl restart does) with the preview
# on, so the new ffmpeg finds the old one's preview.jpg (and segments).
curl -s -o /dev/null "$BASE/replay-preview.php"      # the setup page asks for the preview
for i in $(seq 100); do [ "$(rstatus .preview)" = true ] && break; sleep 0.1; done
is "$(rstatus .preview)" true "preview on before the restart"
kill "$RECPID"; wait "$RECPID" 2>/dev/null
[ -s "$SHM/preview.jpg" ]; check "the old preview.jpg is left behind" $?
rm -f "$SHM/status.json"
"$RECORDER/derbynet-replay" --config "$T/derbynet-replay.conf" >>"$T/recorder.log" 2>&1 &
RECPID=$!
PIDS+=($RECPID)
for i in $(seq 100); do [ "$(rstatus .state)" = ok ] && [ "$(rstatus .preview)" = true ] && break; sleep 0.1; done
is "$(rstatus .state)" ok "recorder recovers to ok after a restart"
is "$(rstatus .preview)" true "preview on again after the restart"
sleep 2
is "$(rstatus .state)" ok "still ok (ffmpeg not exiting over the leftover preview)"
grep -q "already exists" "$T/recorder.log"; [ $? -ne 0 ]; check "ffmpeg never refused to overwrite a file" $?
sleep 4      # buffer for the test clip below

# The test replay, as derbynet-replay-ctl test sends it (raceinfo.php test).
# The clip is replay-skipback (4 s) + replay-record-after (1 s) + the 0.25 s
# scan pad, starting up to one GOP (0.25 s) early.
DERBYNET_WEBSITE_DIR="$WEBSITE" DERBYNET_CONFIG_DIR="$T/config" \
    php "$RECORDER/raceinfo.php" test
check "raceinfo.php test sends the test replay" $?
test60=""
for i in $(seq 80); do
    test60=$(cd "$T/videos" && ls -- test_*_60fps.mp4 2>/dev/null | head -1)
    [ -n "$test60" ] && [ "$(grep -c PLAY_CLIP "$T/received.txt")" = 2 ] && break
    sleep 0.1
done
[ -n "$test60" ]; check "test clip and its 60 fps copy appeared" $?
contains "$(grep PLAY_CLIP "$T/received.txt" | tail -n 1)" "PLAY_CLIP video.php/test_" "PLAY_CLIP for the test clip"
tdur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$T/videos/${test60%_60fps.mp4}.mp4")
awk "BEGIN{d=${tdur:-0}-5.25; exit !(d <= 0.3 && d >= -0.3)}"; check "test clip duration $tdur within 0.3 s of 5.25" $?
tdur60=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$T/videos/$test60")
awk "BEGIN{d=${tdur60:-0}-5.25; exit !(d <= 0.3 && d >= -0.3)}"; check "test 60 fps copy duration $tdur60 within 0.3 s of 5.25" $?

finish
