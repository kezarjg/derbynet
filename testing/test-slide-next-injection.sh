#! /bin/bash

# slide.next's classids parameter must be treated as a list of integers (it is
# on the mirror's public query allowlist).  Run against a fresh venue/mirror
# pair: mirror-pair.sh start && test-slide-next-injection.sh; mirror-pair.sh stop

VENUE_URL=${VENUE_URL:-http://127.0.0.1:8771}
MIRROR_URL=${MIRROR_URL:-http://127.0.0.1:8772}
BASE_URL=$VENUE_URL
set -e -E -o pipefail
source `dirname $0`/common.sh

for BASE_URL in "$VENUE_URL" "$MIRROR_URL"; do
    # An injected UNION would return a fabricated racer row; the database has
    # no racers, so a safe query falls through to the title slide.
    curl_getj "action.php?query=slide.next&mode=racer&classids=0)%20UNION%20SELECT%201,2,3,4,5,6,7,8%20--%20"  | \
        jq -e '(.photo.title == true) and (.outcome.code? // "success") != "failure"' >/dev/null \
        || test_fails "$BASE_URL: injected classids changed the query"
    # Syntax-breaking value must not produce an SQL error
    curl_getj "action.php?query=slide.next&mode=racer&classids=abc)" | \
        jq -e '(.photo.title == true)' >/dev/null \
        || test_fails "$BASE_URL: non-numeric classids caused an error"
    # Ordinary lists still work
    curl_getj "action.php?query=slide.next&mode=racer&classids=1,2" | \
        jq -e '(.photo.title == true)' >/dev/null \
        || test_fails "$BASE_URL: classids=1,2 failed"
    # Empty list: no match, still a valid response
    curl_getj "action.php?query=slide.next&mode=racer&classids=" | \
        jq -e '(.photo.title == true)' >/dev/null \
        || test_fails "$BASE_URL: empty classids failed"
done
echo "slide.next injection test passed"
