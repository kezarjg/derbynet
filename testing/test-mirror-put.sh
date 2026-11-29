#! /bin/bash

# action.mirror.put: whole-table replace on a mirror, guarded by the token.
#
# Run with: mirror-pair.sh start && test-mirror-put.sh; mirror-pair.sh stop

VENUE_URL=${VENUE_URL:-http://127.0.0.1:8771}
MIRROR_URL=${MIRROR_URL:-http://127.0.0.1:8772}
MIRROR_TOKEN=${MIRROR_TOKEN:-test-token}
BASE_URL=$MIRROR_URL
MIRROR_DB=${MIRROR_TEST_DIR:-/tmp/derby-mirror-test}/mirror/derbynet.sqlite3
set -e -E -o pipefail
source `dirname $0`/common.sh

mirror_db() { sqlite3 "$MIRROR_DB" "$1"; }

# put_raw <payload> [header args...]: prints the response body
put_raw() {
    local payload="$1"; shift
    curl -s "$@" --data-urlencode "action=mirror.put" \
         --data-urlencode "payload=$payload" "$MIRROR_URL/action.php" | tee $DEBUG_CURL
}
put() { put_raw "$1" -H "X-Derby-Mirror-Token: $MIRROR_TOKEN"; }
query_classes() { curl_getj "action.php?query=poll&values=classes" | jq -r '.classes | length'; }

rm -f $COOKIES_CURL

PAYLOAD1='{"tables":[
 {"table":"Classes","columns":["classid","class","constituents","rankids","durable","ntrophies","sortorder"],
  "rows":[[1,"Lions","","",0,-1,1],[2,"Tigers","","",0,-1,2]]},
 {"table":"RegistrationInfo","columns":["racerid","carnumber","carname","lastname","firstname","classid","rankid","partitionid","imagefile","carphoto","nosuchcolumn"],
  "rows":[[1,101,"Zoom","Smith","Pat",1,1,1,"/venue/racers/pat.jpg","/venue/cars/zoom.jpg","x"]]},
 {"table":"Kiosks","columns":["address","name","page"],"rows":[["1.2.3.4","bad","kiosks/x"]]}
 ],
 "raceinfo":{"scoring":"1","photo-directory":"/venue/evil","unknown-key":"x"},
 "photo_dirs":{"racers":"/venue/racers","cars":"/venue/cars"}}'

# No header / wrong header: refused
put_raw "$PAYLOAD1" | check_jfailure
put_raw "$PAYLOAD1" -H "X-Derby-Mirror-Token: wrong" | check_jfailure
[ "`mirror_db 'SELECT COUNT(*) FROM Classes'`" = 0 ] || test_fails "refused put changed Classes"

KIOSKS_BEFORE=`mirror_db 'SELECT COUNT(*) FROM Kiosks'`

# Good push
RESPONSE=`put "$PAYLOAD1"`
echo "$RESPONSE" | check_jsuccess
echo "$RESPONSE" | jq -e '.replaced.Classes == 2 and .replaced.RegistrationInfo == 1' >/dev/null \
    || test_fails "replaced counts"
[ "`query_classes`" = 2 ] || test_fails "expected 2 classes on mirror"

RACERS_DIR=`mirror_db "SELECT itemvalue FROM RaceInfo WHERE itemkey = 'photo-directory'"`
CARS_DIR=`mirror_db "SELECT itemvalue FROM RaceInfo WHERE itemkey = 'car-photo-directory'"`
[ -n "$RACERS_DIR" ] && [ -n "$CARS_DIR" ] || test_fails "mirror has no photo directories"
mirror_db "SELECT imagefile FROM RegistrationInfo WHERE racerid = 1" | grep -q "^$RACERS_DIR/pat.jpg$" \
    || test_fails "imagefile not rewritten to $RACERS_DIR"
mirror_db "SELECT carphoto FROM RegistrationInfo WHERE racerid = 1" | grep -q "^$CARS_DIR/zoom.jpg$" \
    || test_fails "carphoto not rewritten to $CARS_DIR"

# RaceInfo: allowlisted keys only
[ "`mirror_db "SELECT itemvalue FROM RaceInfo WHERE itemkey = 'scoring'"`" = 1 ] || test_fails "scoring not set"
[ "`mirror_db "SELECT COUNT(*) FROM RaceInfo WHERE itemkey = 'unknown-key'"`" = 0 ] || test_fails "unknown key written"
[ "`mirror_db "SELECT itemvalue FROM RaceInfo WHERE itemkey = 'photo-directory'"`" = "$RACERS_DIR" ] \
    || test_fails "photo-directory overwritten"

# Table outside the allowlist is ignored
[ "`mirror_db 'SELECT COUNT(*) FROM Kiosks'`" = "$KIOSKS_BEFORE" ] || test_fails "Kiosks changed"

# Nothing sensitive in the response or in ActionHistory
echo "$RESPONSE" | grep -q "$MIRROR_TOKEN" && test_fails "token in response"
echo "$RESPONSE" | grep -q "Zoom" && test_fails "payload in response"
[ "`mirror_db "SELECT COUNT(*) FROM ActionHistory WHERE request LIKE '%mirror%'"`" = 0 ] \
    || test_fails "mirror action recorded in ActionHistory"

# Whole-table replace: second push with one class leaves exactly one
PAYLOAD2='{"tables":[{"table":"Classes","columns":["classid","class"],"rows":[[1,"Lions"]]}]}'
put "$PAYLOAD2" | check_jsuccess
[ "`query_classes`" = 1 ] || test_fails "expected 1 class after second push"

# Votes for awards that are no longer on the ballot are removed
mirror_db "INSERT INTO Votes(awardid, racerid, voterid) VALUES (1, 1, 1), (2, 1, 1)"
PAYLOAD3='{"tables":[{"table":"BallotAwards","columns":["ballotid","awardid","depth"],"rows":[[1,1,1]]}]}'
put "$PAYLOAD3" | check_jsuccess
[ "`mirror_db 'SELECT COUNT(*) FROM Votes WHERE awardid = 2'`" = 0 ] || test_fails "vote for dropped award remains"
[ "`mirror_db 'SELECT COUNT(*) FROM Votes WHERE awardid = 1'`" = 1 ] || test_fails "vote for kept award removed"

echo "test-mirror-put: OK"
