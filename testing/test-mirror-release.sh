#! /bin/bash

# The release switch: standings and award winners stay hidden on the mirror
# until the coordinator ticks "Release standings and award winners to the
# mirror" at the venue.
#
# Run with: mirror-pair.sh start && test-mirror-release.sh; mirror-pair.sh stop

VENUE_URL=${VENUE_URL:-http://127.0.0.1:8771}
MIRROR_URL=${MIRROR_URL:-http://127.0.0.1:8772}
MIRROR_TOKEN=${MIRROR_TOKEN:-test-token}
BASE_URL=$VENUE_URL
MIRROR_DB=${MIRROR_TEST_DIR:-/tmp/derby-mirror-test}/mirror/derbynet.sqlite3
set -e -E -o pipefail
source `dirname $0`/common.sh

mirror_db() { sqlite3 "$MIRROR_DB" "$1"; }

put() {
    curl -s -H "X-Derby-Mirror-Token: $MIRROR_TOKEN" --data-urlencode "action=mirror.put" \
         --data-urlencode "payload=$1" "$MIRROR_URL/action.php" | tee $DEBUG_CURL
}
redirect_of() {
    curl -s -o /dev/null -w '%{redirect_url}' "$MIRROR_URL/$1"
}
status_of() {
    curl -s -o /dev/null -w '%{http_code}' "$MIRROR_URL/$1"
}
expect_hidden() {
    redirect_of standings.php | grep -q 'login.php' || test_fails "standings.php should redirect to login.php"
}
set_release() {
    put "{\"raceinfo\":{\"mirror-release-results\":\"$1\"}}" | check_jsuccess
}

rm -f $COOKIES_CURL

# --- Venue: the checkbox ---
curl_postj action.php "action=role.login&name=RaceCoordinator&password=doyourbest" | check_jsuccess
curl_postj action.php "action=settings.write&mirror-release-results=1&mirror-release-results-checkbox=1" \
    | check_jsuccess
[ "`curl_getj 'action.php?query=settings.list&key=mirror-release-results' | jq -r '.settings["mirror-release-results"]'`" = 1 ] \
    || test_fails "venue setting not on"
curl_postj action.php "action=settings.write&mirror-release-results-checkbox=1" | check_jsuccess
[ "`curl_getj 'action.php?query=settings.list&key=mirror-release-results' | jq -r '.settings["mirror-release-results"]'`" = 0 ] \
    || test_fails "venue setting not off"
SETTINGS_PAGE=`curl -s -b $COOKIES_CURL -c $COOKIES_CURL "$VENUE_URL/settings.php"`
echo "$SETTINGS_PAGE" | grep -q 'Release standings and award winners to the mirror' \
    || test_fails "settings.php lacks the release checkbox label"
rm -f $COOKIES_CURL

# --- Mirror: the switch controls standings ---
set_release 0
expect_hidden
set_release 1
[ "`status_of standings.php`" = 200 ] || test_fails "standings.php should be 200 when released"
set_release 0
expect_hidden

# --- Mirror: Awards.racerid is forced to 0 unless released (R1) ---
PAYLOAD_AWARDS='{"tables":[
 {"table":"RegistrationInfo","columns":["racerid","carnumber","carname","lastname","firstname","classid","rankid","partitionid"],
  "rows":[[7,101,"Zoom","Winnerson","Wendy",1,1,1]]},
 {"table":"Awards","columns":["awardid","awardname","awardtypeid","racerid","sort"],
  "rows":[[1,"Best Paint",1,7,1]]}]}'
put "$PAYLOAD_AWARDS" | check_jsuccess
[ "`mirror_db 'SELECT racerid FROM Awards WHERE awardid = 1'`" = 0 ] \
    || test_fails "unreleased push stored a non-zero Awards.racerid"

# Released in the same payload: the real racerid is stored
put "{\"raceinfo\":{\"mirror-release-results\":\"1\"},${PAYLOAD_AWARDS#\{}" | check_jsuccess
[ "`mirror_db 'SELECT racerid FROM Awards WHERE awardid = 1'`" = 7 ] \
    || test_fails "released push did not store Awards.racerid"

# Explicitly unreleased in the payload overrides a previously released mirror
put "{\"raceinfo\":{\"mirror-release-results\":\"0\"},${PAYLOAD_AWARDS#\{}" | check_jsuccess
[ "`mirror_db 'SELECT racerid FROM Awards WHERE awardid = 1'`" = 0 ] \
    || test_fails "payload's unreleased flag not honored"

# No flag in the payload: the mirror's current value governs
set_release 1
put "$PAYLOAD_AWARDS" | check_jsuccess
[ "`mirror_db 'SELECT racerid FROM Awards WHERE awardid = 1'`" = 7 ] \
    || test_fails "mirror's released value not honored"
set_release 0
put "$PAYLOAD_AWARDS" | check_jsuccess
[ "`mirror_db 'SELECT racerid FROM Awards WHERE awardid = 1'`" = 0 ] \
    || test_fails "mirror's unreleased value not honored"

# A raceinfo-only push that unreleases must blank already-stored winners
put "{\"raceinfo\":{\"mirror-release-results\":\"1\"},${PAYLOAD_AWARDS#\{}" | check_jsuccess
[ "`mirror_db 'SELECT racerid FROM Awards WHERE awardid = 1'`" = 7 ] || test_fails "setup: released winner not stored"
put '{"raceinfo":{"mirror-release-results":"0"}}' | check_jsuccess
[ "`mirror_db 'SELECT COUNT(*) FROM Awards WHERE racerid <> 0'`" = 0 ] \
    || test_fails "raceinfo-only unrelease left winners in Awards"

# The venue no longer has the key at all (sent as null): not released
put "{\"raceinfo\":{\"mirror-release-results\":\"1\"},${PAYLOAD_AWARDS#\{}" | check_jsuccess
[ "`status_of standings.php`" = 200 ] || test_fails "setup: standings.php should be 200 when released"
put "{\"raceinfo\":{\"mirror-release-results\":null},${PAYLOAD_AWARDS#\{}" | check_jsuccess
expect_hidden
[ "`mirror_db "SELECT COUNT(*) FROM RaceInfo WHERE itemkey = 'mirror-release-results'"`" = 0 ] \
    || test_fails "a null release key should be deleted"
[ "`mirror_db 'SELECT COUNT(*) FROM Awards WHERE racerid <> 0'`" = 0 ] \
    || test_fails "winners kept after the release key was removed"

# --- Mirror: no winner names through queries while unreleased ---
mirror_db "INSERT OR REPLACE INTO RaceInfo(itemkey, itemvalue) VALUES ('current_award_key', 'award-1'), ('reveal_current_award', '1')"
curl_getj "action.php?query=award.current" | grep -q "Winnerson" && test_fails "award.current leaks winner"
# snapshot.get (the whole database) isn't served on the mirror at all
SNAPSHOT=`curl -s "$MIRROR_URL/action.php?query=snapshot.get"`
echo "$SNAPSHOT" | grep -q "Winnerson" && test_fails "snapshot.get leaks winner"
echo "$SNAPSHOT" | jq -e '.outcome.code == "notauthorized"' >/dev/null \
    || test_fails "snapshot.get should be refused on the mirror"

echo "test-mirror-release: OK"
