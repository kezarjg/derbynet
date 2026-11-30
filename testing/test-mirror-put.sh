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

# --- Instance id: mirror-local, returned by mirror.put and mirror.votes ---
INSTANCE=`put "$PAYLOAD2" | jq -r '.instance // empty'`
[ ${#INSTANCE} -ge 16 ] || test_fails "mirror.put returned no instance id: '$INSTANCE'"
[ "`put "$PAYLOAD2" | jq -r '.instance'`" = "$INSTANCE" ] || test_fails "instance id not stable"
put '{"raceinfo":{"mirror-instance":"from-the-venue"}}' | check_jsuccess
[ "`put "$PAYLOAD2" | jq -r '.instance'`" = "$INSTANCE" ] || test_fails "the venue changed the instance id"
votes_query() {
    curl -s -H "X-Derby-Mirror-Token: $MIRROR_TOKEN" "$MIRROR_URL/action.php?query=mirror.votes"
}
[ "`votes_query | jq -r '.instance'`" = "$INSTANCE" ] || test_fails "mirror.votes lacks the instance id"

# --- RaceInfo keys sent as null are deleted (allowlisted keys only) ---
put '{"raceinfo":{"scoring":"2","lane_count":"4"}}' | check_jsuccess
[ "`mirror_db "SELECT itemvalue FROM RaceInfo WHERE itemkey = 'scoring'"`" = 2 ] || test_fails "scoring not set"
put '{"raceinfo":{"scoring":null,"lane_count":"4","photo-directory":null,"schema":null}}' | check_jsuccess
[ "`mirror_db "SELECT COUNT(*) FROM RaceInfo WHERE itemkey = 'scoring'"`" = 0 ] \
    || test_fails "a null RaceInfo key was not deleted"
[ "`mirror_db "SELECT itemvalue FROM RaceInfo WHERE itemkey = 'lane_count'"`" = 4 ] || test_fails "lane_count lost"
[ "`mirror_db "SELECT itemvalue FROM RaceInfo WHERE itemkey = 'photo-directory'"`" = "$RACERS_DIR" ] \
    || test_fails "a non-allowlisted null key deleted photo-directory"
[ "`mirror_db "SELECT COUNT(*) FROM RaceInfo WHERE itemkey = 'schema'"`" = 1 ] \
    || test_fails "a non-allowlisted null key deleted schema"

# --- Looking at the ballot doesn't create a voter on the mirror ---
put '{"raceinfo":{"balloting":"closed"}}' | check_jsuccess
VOTERS_BEFORE=`mirror_db 'SELECT COUNT(*) FROM Voters'`
for i in 1 2 3; do curl -s "$MIRROR_URL/action.php?query=ballot.get" >/dev/null; done
put '{"raceinfo":{"balloting":"open"}}' | check_jsuccess
for i in 1 2 3; do curl -s "$MIRROR_URL/action.php?query=ballot.get" >/dev/null; done
[ "`mirror_db 'SELECT COUNT(*) FROM Voters'`" = "$VOTERS_BEFORE" ] \
    || test_fails "query.ballot.get created voters on the mirror"
curl -s "$MIRROR_URL/action.php?query=ballot.get" | jq -e 'has("ballot")' >/dev/null \
    || test_fails "query.ballot.get should still answer with a ballot"

# --- An empty mirror (database lost): mirror.votes answers, with no instance ---
mirror_db "DROP TABLE Votes; DROP TABLE Voters; DELETE FROM RaceInfo WHERE itemkey IN ('schema', 'mirror-instance')"
votes_query | jq -e '.voters == [] and .votes == [] and .instance == ""' >/dev/null \
    || test_fails "mirror.votes on an empty mirror: `votes_query`"

echo "test-mirror-put: OK"
