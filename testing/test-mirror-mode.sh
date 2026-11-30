#! /bin/bash

# Mirror mode: only vote.cast and mirror.* actions are accepted, only the
# queries and pages parents use are served, standings routes need VIEW_AWARDS
# (not granted until results are released).  The venue is unaffected.
#
# Run with: mirror-pair.sh start && test-mirror-mode.sh; mirror-pair.sh stop

VENUE_URL=${VENUE_URL:-http://127.0.0.1:8771}
MIRROR_URL=${MIRROR_URL:-http://127.0.0.1:8772}
BASE_URL=$MIRROR_URL
HERE="$(cd "$(dirname "$0")" && pwd)"
WEBSITE="$HERE/../website"
set -e -E -o pipefail
source `dirname $0`/common.sh

# Must match MIRROR_PUBLIC_PAGES in website/inc/mirror-constants.inc
PUBLIC_PAGES="index.php racer-results.php ondeck.php vote.php standings.php
              kiosk.php slideshow.php slide.php image.php photo.php action.php"

redirect_of() {  # $1=url tail; prints the redirect location, if any
    curl -s -o /dev/null -w '%{redirect_url}' -b $COOKIES_CURL -c $COOKIES_CURL "$BASE_URL/$1"
}
status_of() {  # $1=url tail [curl args...]; prints the HTTP status
    local tail="$1"; shift
    curl -s -o /dev/null -w '%{http_code}' -b $COOKIES_CURL -c $COOKIES_CURL "$@" "$BASE_URL/$tail"
}

expect_login_redirect() {
    redirect_of "$1" | grep -q 'login.php' || test_fails "$1 should redirect to login.php"
}
expect_status() {  # $1=expected status, $2=url tail [curl args...]
    local want="$1"; shift
    local got
    got=`status_of "$@"`
    [ "$got" = "$want" ] || test_fails "$1: expected HTTP $want, got $got"
}
expect_refused_query() {  # $1=query string after query=
    curl -s -b $COOKIES_CURL -c $COOKIES_CURL "$BASE_URL/action.php?query=$1" | tee $DEBUG_CURL \
        | jq -e '.outcome.code == "notauthorized"' >/dev/null \
        || test_fails "query $1 should be refused on the mirror"
}

rm -f $COOKIES_CURL

# --- Mirror: actions ---
BASE_URL=$MIRROR_URL
curl_postj action.php "action=role.login&name=RaceCoordinator&password=doyourbest" | check_jfailure
curl_postj action.php "action=racer.add&firstname=A&lastname=B&carnumber=1&exclude=0" | check_jfailure
curl_postj action.php "action=setup.nodata&connection_string=sqlite:/tmp/nope" | check_jfailure

# --- Mirror: queries outside the allowlist are refused ---
expect_refused_query "file.directory.nodata&path=/tmp"
expect_refused_query "file.stat&path=/etc/passwd"
expect_refused_query "settings.list"
expect_refused_query "settings.list&key=ballot_password"
expect_refused_query "settings.list&key=balloting,ballot_password"
expect_refused_query "stats"
expect_refused_query "snapshot.get"
expect_refused_query "award.list"
expect_refused_query "ballot.results"
expect_refused_query "racer.list"
expect_refused_query "role.list"
expect_refused_query "poll.kiosk&address=x"
expect_refused_query "timer.log"
expect_refused_query "database.check"
expect_refused_query "nosuch.query"

# ... and the ones parent-facing pages use are answered
curl_getj "action.php?query=poll&values=racers" | jq -e 'has("racers")' >/dev/null || \
    test_fails "query.poll should return racers on the mirror"
curl_getj "action.php?query=poll.results" | jq -e '.outcome.code != "notauthorized"' >/dev/null || \
    test_fails "query.poll.results should be answered on the mirror"
curl_getj "action.php?query=settings.list&key=balloting" \
    | jq -e '(.settings | has("balloting")) and (.settings | has("db-connection") | not)' >/dev/null \
    || test_fails "settings.list&key=balloting should answer, without the db connection"
curl_getj "action.php?query=ballot.get" | jq -e '.outcome.code != "notauthorized"' >/dev/null || \
    test_fails "query.ballot.get should be answered on the mirror"
curl_getj "action.php?query=award.current" | jq -e '.outcome.code != "notauthorized"' >/dev/null || \
    test_fails "query.award.current should be answered on the mirror"
curl_getj "action.php?query=slide.next&mode=title" | jq -e '.outcome.code != "notauthorized"' >/dev/null || \
    test_fails "query.slide.next should be answered on the mirror"

# --- Mirror: pages outside the allowlist are refused ---
expect_status 403 "render-document.php/award/SimpleAwardDocument?ids=0)%20UNION%20SELECT%201,2,3,4,5,6%20--"
expect_status 403 post-timer-log.php --data-binary "filler"
expect_status 403 "kiosk.php"          # registering a kiosk writes to the database
expect_status 403 "kiosk.php?address=x"
for page in `cd "$WEBSITE" && ls *.php`; do
    case " `echo $PUBLIC_PAGES` " in
        *" $page "*) ;;
        *) expect_status 403 "$page" ;;
    esac
done

# ... and the public ones still work
expect_status 200 index.php
expect_status 200 racer-results.php
expect_status 200 ondeck.php
expect_status 200 vote.php
expect_status 200 slideshow.php
expect_status 200 "kiosk.php?page=kiosks/now-racing.kiosk"
expect_status 200 "slide.php/title"
INDEX=`curl -s "$MIRROR_URL/index.php"`
for hidden in about.php login.php export.php; do
    echo "$INDEX" | grep -q "href='$hidden" && test_fails "mirror index.php links to $hidden"
done
echo "$INDEX" | grep -q "href='racer-results.php" || test_fails "mirror index.php lacks Results By Racer"

expect_login_redirect standings.php
expect_login_redirect "kiosk.php?page=kiosks/standings.kiosk"

# --- Venue ---
rm -f $COOKIES_CURL
BASE_URL=$VENUE_URL
expect_status 200 about.php
expect_status 200 login.php
expect_status 200 kiosk.php?address=x
INDEX=`curl -s "$VENUE_URL/index.php"`
echo "$INDEX" | grep -q "href='about.php" || test_fails "venue index.php lost the About link"
curl_postj action.php "action=role.login&name=RaceCoordinator&password=doyourbest" | check_jsuccess
curl_getj "action.php?query=settings.list" | jq -e '.settings | has("db-connection")' >/dev/null \
    || test_fails "venue settings.list should be unchanged"
curl_getj "action.php?query=racer.list" | jq -e 'has("racers")' >/dev/null \
    || test_fails "venue racer.list should be answered"
expect_status 200 setup.php
# Award ids are numbers: a stray parenthesis (or an injected UNION) is not SQL
expect_status 200 "render-document.php/award/SimpleAwardDocument?ids=1,2"
expect_status 200 "render-document.php/award/SimpleAwardDocument?ids=0)"
expect_status 200 "render-document.php/award/SimpleAwardDocument?ids=0)%20UNION%20SELECT%201,2,3,4,5,6%20--"
rm -f $COOKIES_CURL

echo "test-mirror-mode: OK"
