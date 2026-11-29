#! /bin/bash
#
# Start or stop a venue/mirror pair of PHP built-in servers for testing.
#
#   venue:  127.0.0.1:8771, DERBYNET_CONFIG_DIR=$T/venue
#   mirror: 127.0.0.1:8772, DERBYNET_CONFIG_DIR=$T/mirror (with a mirror-token)
#
# Each server gets its own SQLite database.  Test scripts use the defaults
#   VENUE_URL=http://127.0.0.1:8771 MIRROR_URL=http://127.0.0.1:8772
#   MIRROR_TOKEN=test-token
# Scratch directory $T defaults to /tmp/derby-mirror-test (override with
# MIRROR_TEST_DIR).

set -e -E -o pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WEBSITE="$HERE/../website"
T="${MIRROR_TEST_DIR:-/tmp/derby-mirror-test}"
export VENUE_URL=http://127.0.0.1:8771
export MIRROR_URL=http://127.0.0.1:8772
export MIRROR_TOKEN=test-token

stop_servers() {
    pgrep -f "^php .*-S 127.0.0.1:877[12] " | xargs -r kill 2>/dev/null || true
}

start_one() {  # $1=port $2=name
    mkdir -p "$T/$2"
    (cd "$WEBSITE" && DERBYNET_CONFIG_DIR="$T/$2" \
        nohup php -d auto_prepend_file="$HERE/mirror-env.php" -S "127.0.0.1:$1" -t "$WEBSITE" >"$T/$2.log" 2>&1 &)
    for i in $(seq 50); do
        curl -s -o /dev/null "http://127.0.0.1:$1/" && break
        sleep 0.1
    done
    # Create the database through the normal setup action
    jar="$T/$2.cookies"
    rm -f "$jar"
    curl -s -c "$jar" -b "$jar" -o /dev/null "http://127.0.0.1:$1/action.php?query=poll"
    curl -s -c "$jar" -b "$jar" \
         --data-urlencode "action=setup.nodata" \
         --data-urlencode "connection_string=sqlite:$T/$2/derbynet.sqlite3" \
         --data-urlencode "dbuser=" --data-urlencode "dbpass=" \
         "http://127.0.0.1:$1/action.php" | jq -e '.outcome.summary == "success"' >/dev/null \
        || { echo "Database setup failed for $2" >&2; exit 1; }
}

case "$1" in
    start)
        # banner.inc is a git-ignored build product (see build.xml); standings.php
        # and export.php need it.
        if [ ! -f "$WEBSITE/inc/banner.inc" ]; then
            sed -e 's/@BRANCH@/dev/' "$HERE/../templates/banner.inc" > "$WEBSITE/inc/banner.inc"
        fi
        stop_servers
        rm -rf "$T"
        mkdir -p "$T"
        start_one 8771 venue
        start_one 8772 mirror
        # The token file goes in after setup, so setup.nodata isn't refused.
        echo "$MIRROR_TOKEN" > "$T/mirror/mirror-token"
        ;;
    stop)
        stop_servers
        ;;
    *)
        echo "Usage: $0 start|stop" >&2
        exit 1
        ;;
esac
