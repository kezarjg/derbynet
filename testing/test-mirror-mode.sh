#! /bin/bash

# Mirror mode: only vote.cast and mirror.* actions are accepted, standings
# routes need VIEW_AWARDS (not granted until results are released), queries
# stay readable.  The venue is unaffected.
#
# Run with: mirror-pair.sh start && test-mirror-mode.sh; mirror-pair.sh stop

VENUE_URL=${VENUE_URL:-http://127.0.0.1:8771}
MIRROR_URL=${MIRROR_URL:-http://127.0.0.1:8772}
BASE_URL=$MIRROR_URL
set -e -E -o pipefail
source `dirname $0`/common.sh

redirect_of() {  # $1=url tail; prints the redirect location, if any
    curl -s -o /dev/null -w '%{redirect_url}' -b $COOKIES_CURL -c $COOKIES_CURL "$BASE_URL/$1"
}

expect_login_redirect() {
    redirect_of "$1" | grep -q 'login.php' || test_fails "$1 should redirect to login.php"
}

rm -f $COOKIES_CURL

# --- Mirror ---
BASE_URL=$MIRROR_URL
curl_postj action.php "action=role.login&name=RaceCoordinator&password=doyourbest" | check_jfailure
curl_postj action.php "action=racer.add&firstname=A&lastname=B&carnumber=1&exclude=0" | check_jfailure
curl_postj action.php "action=setup.nodata&connection_string=sqlite:/tmp/nope" | check_jfailure

expect_login_redirect standings.php
expect_login_redirect export.php
expect_login_redirect export-json.php
expect_login_redirect "kiosk.php?page=kiosks/standings.kiosk"

# Reads are allowed
curl_getj "action.php?query=poll&values=racers" | jq -e 'has("racers")' >/dev/null || \
    test_fails "query.poll should return racers on the mirror"

# --- Venue ---
rm -f $COOKIES_CURL
BASE_URL=$VENUE_URL
curl_postj action.php "action=role.login&name=RaceCoordinator&password=doyourbest" | check_jsuccess
rm -f $COOKIES_CURL

echo "test-mirror-mode: OK"
