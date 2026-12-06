#! /bin/bash
#
# Runs testing/puppeteer/replay-clip-test.js against replay.php.  Starts its own
# PHP built-in server (127.0.0.1, scratch config + SQLite DB), generates a tiny
# a.mp4 with ffmpeg, and cleans up on exit.  Needs php, sqlite3, curl, ffmpeg,
# node with puppeteer.
#
# Overrides (environment):
#   NODE_PATH                   where puppeteer is installed
#   PUPPETEER_EXECUTABLE_PATH   Chrome binary (launched with --no-sandbox)
#   REPLAY_MODE_TEST_DIR        scratch directory
#   REPLAY_MODE_TEST_PORT       port for the PHP server (default 8783)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WEBSITE="$HERE/../website"
T="${REPLAY_MODE_TEST_DIR:-/tmp/derby-replay-mode-test}"
PORT="${REPLAY_MODE_TEST_PORT:-8783}"
BASE="http://127.0.0.1:$PORT"
PIDS=()

cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT

export PATH="$PATH:$HOME/.local/bin"
export NODE_PATH="${NODE_PATH:-/home/devuser/geothermal/node_modules}"
if [ -z "${PUPPETEER_EXECUTABLE_PATH:-}" ]; then
    PUPPETEER_EXECUTABLE_PATH="$(ls -d "$HOME"/.cache/puppeteer/chrome/linux-*/chrome-linux64/chrome 2>/dev/null | head -1)"
fi
export PUPPETEER_EXECUTABLE_PATH

if curl -s -o /dev/null "$BASE/"; then echo "Port $PORT is already in use"; exit 2; fi

rm -rf "$T"; mkdir -p "$T/config" "$T/videos"
[ -f "$WEBSITE/inc/banner.inc" ] || sed -e 's/@BRANCH@/dev/' "$HERE/../templates/banner.inc" > "$WEBSITE/inc/banner.inc"
ffmpeg -y -loglevel error -f lavfi -i testsrc2=size=160x90:rate=30 -t 0.5 -pix_fmt yuv420p -c:v libx264 "$T/videos/a.mp4" \
    || { echo "ffmpeg failed to generate a.mp4"; exit 2; }

(cd "$WEBSITE" && DERBYNET_CONFIG_DIR="$T/config" exec php -d auto_prepend_file="$HERE/mirror-env.php" \
    -S "127.0.0.1:$PORT" -t "$WEBSITE" >"$T/php.log" 2>&1) &
PIDS+=($!)
for i in $(seq 50); do curl -s -o /dev/null "$BASE/" && break; sleep 0.1; done

JAR="$T/cookies"
curl -s -c "$JAR" -o /dev/null "$BASE/action.php?query=poll"
curl -s -b "$JAR" -c "$JAR" "$BASE/action.php" --data-urlencode "action=setup.nodata" \
    --data-urlencode "connection_string=sqlite:$T/config/derbynet.sqlite3" \
    --data-urlencode dbuser= --data-urlencode dbpass= | grep -q '"summary": *"success"' \
    || { echo "database setup failed"; exit 2; }

export REPLAY_TEST_DB="$T/config/derbynet.sqlite3"
sqlite3 "$REPLAY_TEST_DB" "INSERT INTO RaceInfo(ItemKey, ItemValue) VALUES('video-directory','$T/videos'),('_websocket_url','/derbynet/ws');"

node "$HERE/puppeteer/replay-clip-test.js" "$BASE"
