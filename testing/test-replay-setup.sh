#! /bin/bash
#
# Runs testing/puppeteer/replay-setup-test.js against replay-setup.php (the
# replay recorder's camera setup page), and checks the settings.php link and
# the page's permission.  Starts its own PHP built-in server (127.0.0.1,
# scratch config + SQLite DB) and cleans up on exit.  Needs php, curl, node
# with puppeteer.
#
# Overrides (environment):
#   NODE_PATH                   where puppeteer is installed
#   PUPPETEER_EXECUTABLE_PATH   Chrome binary (launched with --no-sandbox)
#   REPLAY_SETUP_TEST_DIR       scratch directory
#   REPLAY_SETUP_TEST_PORT      port for the PHP server (default 8784)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WEBSITE="$HERE/../website"
T="${REPLAY_SETUP_TEST_DIR:-/tmp/derby-replay-setup-test}"
PORT="${REPLAY_SETUP_TEST_PORT:-8784}"
BASE="http://127.0.0.1:$PORT"
PIDS=()

cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT

export NODE_PATH="${NODE_PATH:-/home/devuser/geothermal/node_modules}"
if [ -z "${PUPPETEER_EXECUTABLE_PATH:-}" ]; then
    PUPPETEER_EXECUTABLE_PATH="$(ls -d "$HOME"/.cache/puppeteer/chrome/linux-*/chrome-linux64/chrome 2>/dev/null | head -1)"
fi
export PUPPETEER_EXECUTABLE_PATH

if curl -s -o /dev/null "$BASE/"; then echo "Port $PORT is already in use"; exit 2; fi

rm -rf "$T"; mkdir -p "$T/config" "$T/tmp"
[ -f "$WEBSITE/inc/banner.inc" ] || sed -e 's/@BRANCH@/dev/' "$HERE/../templates/banner.inc" > "$WEBSITE/inc/banner.inc"

(cd "$WEBSITE" && TMPDIR="$T/tmp" DERBYNET_CONFIG_DIR="$T/config" exec php -d auto_prepend_file="$HERE/mirror-env.php" -S "127.0.0.1:$PORT" -t "$WEBSITE" >"$T/php.log" 2>&1) &
PIDS+=($!)
for i in $(seq 50); do curl -s -o /dev/null "$BASE/" && break; sleep 0.1; done

JAR="$T/cookies"
curl -s -c "$JAR" -o /dev/null "$BASE/action.php?query=poll"
curl -s -b "$JAR" -c "$JAR" "$BASE/action.php" --data-urlencode "action=setup.nodata" \
    --data-urlencode "connection_string=sqlite:$T/config/derbynet.sqlite3" \
    --data-urlencode dbuser= --data-urlencode dbpass= | grep -q '"summary": *"success"' \
    || { echo "database setup failed"; exit 2; }

FAILED=0
check() { if [ "$2" != "$3" ]; then echo "FAIL: $1 (wanted '$3', got '$2')"; FAILED=1; else echo "ok: $1"; fi; }

# Not logged in: redirected to the login page.
check "page needs login" "$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' "$BASE/replay-setup.php")" "302 $BASE/login.php"

# Logged in as the race coordinator, the page is served; settings.php links to
# it only once a recorder report exists.
curl -s -b "$JAR" -c "$JAR" "$BASE/action.php" --data-urlencode "action=role.login" \
    --data-urlencode "name=RaceCoordinator" --data-urlencode "password=doyourbest" >/dev/null
check "page served" "$(curl -s -b "$JAR" -o /dev/null -w '%{http_code}' "$BASE/replay-setup.php")" "200"
check "no settings link without a report" "$(curl -s -b "$JAR" "$BASE/settings.php" | grep -c 'replay-setup.php')" "0"
curl -s -b "$JAR" "$BASE/action.php" --data-urlencode "action=replay.recorder-report" \
    --data-urlencode 'report={"state":"ok","fps":120}' | grep -q '"summary": *"success"' \
    || { echo "report post failed"; FAILED=1; }
check "settings link with a report" "$(curl -s -b "$JAR" "$BASE/settings.php" | grep -c 'replay-setup.php')" "1"

node "$HERE/puppeteer/replay-setup-test.js" "$BASE" || FAILED=1
[ $FAILED = 0 ] && echo "ALL PASS" || { echo "FAILURES; php log: $T/php.log"; exit 1; }
