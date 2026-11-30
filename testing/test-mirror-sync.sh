#! /bin/bash

# The venue sync agent (extras/venue/derby-mirror): pushing changed tables to
# the mirror, and pulling votes back.
#
# Run with: mirror-pair.sh start && test-mirror-sync.sh; mirror-pair.sh stop

VENUE_URL=${VENUE_URL:-http://127.0.0.1:8771}
MIRROR_URL=${MIRROR_URL:-http://127.0.0.1:8772}
MIRROR_TOKEN=${MIRROR_TOKEN:-test-token}
BASE_URL=$VENUE_URL
T=${MIRROR_TEST_DIR:-/tmp/derby-mirror-test}
MIRROR_DB=$T/mirror/derbynet.sqlite3
HERE="$(cd "$(dirname "$0")" && pwd)"
AGENT="$HERE/../extras/venue/derby-mirror"
set -e -E -o pipefail
source `dirname $0`/common.sh

mirror_db() { sqlite3 "$MIRROR_DB" "$1"; }
venue_db() { sqlite3 -cmd '.timeout 5' "$T/venue/derbynet.sqlite3" "$1"; }

# Scratch config and state for the agent
AGENT_DIR=$T/agent
rm -rf "$AGENT_DIR"
mkdir -p "$AGENT_DIR/state"
cat > "$AGENT_DIR/derby-mirror.conf" <<CONF
mirror_url = $MIRROR_URL
token = $MIRROR_TOKEN
public_url = $MIRROR_URL
venue_config_dir = $T/venue
state_dir = $AGENT_DIR/state
website_dir = $HERE/../website
CONF

agent() { php "$AGENT" --config "$AGENT_DIR/derby-mirror.conf" "$@"; }
tables_sent() { agent --status | jq -r '.tables_sent | length'; }
sent_names() { agent --status | jq -r '.tables_sent | join(",")'; }
racer_count() {  # $1 = base url
    if [ "$1" = "$MIRROR_URL" ]; then
        # The mirror doesn't answer racer.list
        mirror_db 'SELECT COUNT(*) FROM RegistrationInfo'
        return
    fi
    # Cookie jars are shared by host, not port, so keep the mirror's session
    # out of the venue login's jar.
    curl -s -b "$AGENT_DIR/q.cookies" -c "$AGENT_DIR/q.cookies" "$1/action.php?query=racer.list" | jq '.racers | length'
}

rm -f $COOKIES_CURL
user_login_coordinator

# --- Venue data: a roster and one award with a recipient ---
`dirname $0`/reset-database.sh $VENUE_URL
`dirname $0`/import-roster.sh $VENUE_URL
user_login_coordinator
curl_postj action.php "action=award.import&awardname=Best Paint&awardtype=Design Trophy&carnumber=101" \
    | check_jsuccess
VENUE_RACERS=`racer_count $VENUE_URL`
[ "$VENUE_RACERS" -gt 0 ] || test_fails "venue has no racers"

# --- First round: everything goes over ---
agent --once || test_fails "first --once failed"
[ "`racer_count $MIRROR_URL`" = "$VENUE_RACERS" ] \
    || test_fails "mirror racer count != venue ($VENUE_RACERS)"
[ "`mirror_db 'SELECT COUNT(*) FROM Awards'`" = 1 ] || test_fails "mirror should have the award"
[ "`mirror_db 'SELECT racerid FROM Awards'`" = 0 ] || test_fails "unreleased Awards.racerid should be 0"
[ "`mirror_db "SELECT itemvalue FROM RaceInfo WHERE itemkey = 'photos-on-now-racing'"`" != "" ] \
    || test_fails "RaceInfo not pushed"
agent --status | jq -e '.ok == true' >/dev/null || test_fails "status not ok"

# --- Nothing changed: nothing sent ---
agent --once || test_fails "second --once failed"
[ "`tables_sent`" = 0 ] || test_fails "idle round sent tables: `sent_names`"

# --- One racer renamed: only RegistrationInfo goes ---
curl_postj action.php "action=racer.edit&racer=1&firstname=Renamed&lastname=Person" \
    | check_jsuccess
agent --once || test_fails "third --once failed"
[ "`sent_names`" = "RegistrationInfo" ] || test_fails "expected only RegistrationInfo, got: `sent_names`"
[ "`mirror_db 'SELECT firstname FROM RegistrationInfo WHERE racerid = 1'`" = Renamed ] \
    || test_fails "rename did not reach the mirror"

# --- A failed push: non-zero exit, signatures untouched; next good round sends ---
curl_postj action.php "action=racer.edit&racer=2&firstname=Again" | check_jsuccess
sed -e 's/^token = .*/token = wrong-token/' "$AGENT_DIR/derby-mirror.conf" > "$AGENT_DIR/bad.conf"
cp "$AGENT_DIR/state/signatures.json" "$AGENT_DIR/sig.before"
if php "$AGENT" --config "$AGENT_DIR/bad.conf" --once; then
    test_fails "--once with a wrong token should fail"
fi
cmp -s "$AGENT_DIR/state/signatures.json" "$AGENT_DIR/sig.before" \
    || test_fails "signatures.json changed after a failed push"
php "$AGENT" --config "$AGENT_DIR/bad.conf" --status | jq -e '.ok == false' >/dev/null \
    || test_fails "status should report the failure"
agent --once || test_fails "good --once after failure failed"
[ "`sent_names`" = "RegistrationInfo" ] || test_fails "pending table not sent after failure: `sent_names`"
[ "`mirror_db 'SELECT firstname FROM RegistrationInfo WHERE racerid = 2'`" = Again ] \
    || test_fails "pending change did not reach the mirror"

# --- Release switch: the real racerid appears, only Awards resent ---
VENUE_AWARD_RACERID=`sqlite3 $T/venue/derbynet.sqlite3 'SELECT racerid FROM Awards'`
[ "$VENUE_AWARD_RACERID" != 0 ] || test_fails "venue award has no racerid"
curl_postj action.php "action=settings.write&mirror-release-results=1&mirror-release-results-checkbox=1" \
    | check_jsuccess
agent --once || test_fails "release --once failed"
[ "`mirror_db 'SELECT racerid FROM Awards'`" = "$VENUE_AWARD_RACERID" ] \
    || test_fails "released Awards.racerid not on the mirror"
sent_names | grep -q Awards || test_fails "release did not resend Awards: `sent_names`"

# --- --force-all clears the signatures ---
agent --once --force-all || test_fails "force-all failed"
[ "`tables_sent`" = 11 ] || test_fails "force-all should send all 11 tables, sent `tables_sent`"

# Unrelease again so later tests start clean
curl_postj action.php "action=settings.write&mirror-release-results-checkbox=1" | check_jsuccess
agent --once || test_fails "unrelease --once failed"
[ "`mirror_db 'SELECT racerid FROM Awards'`" = 0 ] || test_fails "unrelease did not blank Awards.racerid"

# --- Photos: new and changed files go over, once ---
VP=$T/venue-photos
rm -rf "$VP"; mkdir -p "$VP/racers/0-cropped" "$VP/cars"
php -r 'foreach (array_slice($argv, 1) as $f) { $im = imagecreatetruecolor(8, 8); imagejpeg($im, $f); }' \
    "$VP/racers/x.jpg" "$VP/racers/0-cropped/x.jpg" "$VP/cars/c.jpg"
echo "not a photo of ours" > "$T/outside.jpg"
ln -s "$T/outside.jpg" "$VP/racers/link.jpg"     # points out of the photo directory
venue_db "UPDATE RaceInfo SET itemvalue = '$VP/racers' WHERE itemkey = 'photo-directory';
          UPDATE RaceInfo SET itemvalue = '$VP/cars' WHERE itemkey = 'car-photo-directory';
          UPDATE RegistrationInfo SET imagefile = '$VP/racers/x.jpg', carphoto = '$VP/cars/c.jpg'
            WHERE racerid = 1"
agent --once || test_fails "photo --once failed"
[ "`agent --status | jq .photos_sent`" = 3 ] || test_fails "expected 3 photos sent, got `agent --status | jq .photos_sent`"
mirror_photo_ctype() {
    curl -s -o /dev/null -w '%{http_code} %{content_type}' "$MIRROR_URL/photo.php/$1"
}
[ "`mirror_photo_ctype head/racer/1/cropped`" = "200 image/jpeg" ] \
    || test_fails "mirror racer photo: `mirror_photo_ctype head/racer/1/cropped`"
[ "`mirror_photo_ctype car/racer/1`" = "200 image/jpeg" ] \
    || test_fails "mirror car photo: `mirror_photo_ctype car/racer/1`"
[ ! -e "$T/mirror/racers/link.jpg" ] || test_fails "a symlink out of the photo directory was uploaded"
cmp "$VP/racers/0-cropped/x.jpg" "$T/mirror/racers/0-cropped/x.jpg" || test_fails "uploaded photo differs"

agent --once || test_fails "idle photo --once failed"
[ "`agent --status | jq .photos_sent`" = 0 ] || test_fails "idle round sent photos"

# A changed file is sent again
sleep 1
php -r '$im = imagecreatetruecolor(16, 16); imagejpeg($im, $argv[1]);' "$VP/racers/0-cropped/x.jpg"
agent --once || test_fails "changed photo --once failed"
[ "`agent --status | jq .photos_sent`" = 1 ] || test_fails "changed photo not resent"
cmp "$VP/racers/0-cropped/x.jpg" "$T/mirror/racers/0-cropped/x.jpg" || test_fails "changed photo not updated"

# A failure at the photo step (the mirror's cars directory isn't writable): the
# round fails, the file isn't recorded; once fixed it is uploaded and recorded.
cp "$VP/cars/c.jpg" "$VP/cars/d.jpg"
chmod 555 "$T/mirror/cars"
if agent --once; then
    chmod 755 "$T/mirror/cars"
    test_fails "--once should fail when the mirror can't write the photo"
fi
chmod 755 "$T/mirror/cars"
agent --status | jq -e '.ok == false' >/dev/null || test_fails "status should report the photo failure"
jq -e 'has("cars:d.jpg") | not' "$AGENT_DIR/state/photos.json" >/dev/null \
    || test_fails "a photo that failed to upload was recorded"
[ ! -e "$T/mirror/cars/d.jpg" ] || test_fails "d.jpg reached a read-only directory"
agent --once || test_fails "photo --once after fixing the directory failed"
[ "`agent --status | jq .photos_sent`" = 1 ] || test_fails "failed photo not retried"
jq -e 'has("cars:d.jpg")' "$AGENT_DIR/state/photos.json" >/dev/null || test_fails "d.jpg not recorded after upload"
[ -f "$T/mirror/cars/d.jpg" ] || test_fails "d.jpg not on the mirror"

# One poison file (unreadable here, so it sorts and fails before the good one) doesn't block the
# others, but the round still fails; non-image files are never tried.
cp "$VP/cars/c.jpg" "$VP/racers/zz-good.jpg"
cp "$VP/cars/c.jpg" "$VP/racers/bad-unreadable.jpg"
chmod 000 "$VP/racers/bad-unreadable.jpg"
echo "<?php" > "$VP/racers/shell.php"
mkdir -p "$VP/racers/.thumbnails"
cp "$VP/cars/c.jpg" "$VP/racers/.thumbnails/x.jpg"
if agent --once 2>"$AGENT_DIR/err.txt"; then
    test_fails "--once should fail while a photo is refused"
fi
grep -q 'bad-unreadable.jpg' "$AGENT_DIR/err.txt" || test_fails "poison file not logged"
grep -q "$MIRROR_TOKEN" "$AGENT_DIR/err.txt" && test_fails "token in the log"
grep -q 'shell.php' "$AGENT_DIR/err.txt" && test_fails "non-image file was tried"
grep -q 'thumbnails' "$AGENT_DIR/err.txt" && test_fails "dot directory was tried"
[ -f "$T/mirror/racers/zz-good.jpg" ] || test_fails "good photo blocked by the poison file"
jq -e 'has("racers:zz-good.jpg")' "$AGENT_DIR/state/photos.json" >/dev/null || test_fails "good photo not recorded"
[ ! -e "$T/mirror/racers/shell.php" ] || test_fails "shell.php uploaded"
rm -f "$VP/racers/bad-unreadable.jpg"
agent --once || test_fails "--once after removing the poison file failed"

# The photo endpoint refuses paths that escape the photo directory (and needs the token)
photo_post() {  # $1 = kind, $2 = relpath
    curl -s -H "X-Derby-Mirror-Token: $MIRROR_TOKEN" \
         -F "action=mirror.photo" -F "kind=$1" -F "relpath=$2" -F "file=@$VP/cars/c.jpg;type=image/jpeg" \
         "$MIRROR_URL/action.php"
}
photo_post racers ../evil.jpg | check_jfailure
photo_post racers 0-cropped/../../evil.jpg | check_jfailure
photo_post racers /tmp/evil-abs.jpg | check_jfailure
photo_post racers "" | check_jfailure
photo_post racers x.php | check_jfailure
photo_post racers .htaccess | check_jfailure
photo_post racers 0-cropped/.hidden.jpg | check_jfailure
photo_post racers .hid/x.jpg | check_jfailure
photo_post racers noext | check_jfailure
photo_post bogus x.jpg | check_jfailure
curl -s -H "X-Derby-Mirror-Token: wrong" -F action=mirror.photo -F kind=racers -F relpath=w.jpg \
     -F "file=@$VP/cars/c.jpg" "$MIRROR_URL/action.php" | check_jfailure
[ ! -e "$T/mirror/evil.jpg" ] && [ ! -e "$T/evil.jpg" ] && [ ! -e /tmp/evil-abs.jpg ] \
    && [ ! -e "$T/mirror/racers/w.jpg" ] && [ ! -e "$T/mirror/racers/x.php" ] \
    && [ ! -e "$T/mirror/racers/.htaccess" ] && [ ! -e "$T/mirror/racers/0-cropped/.hidden.jpg" ] || test_fails "a refused photo was written"
photo_post cars ok/new.jpg | check_jsuccess
[ -f "$T/mirror/cars/ok/new.jpg" ] || test_fails "photo in a new subdirectory not written"

# --- Votes come back from the mirror ---
VOTER_JAR=$AGENT_DIR/voter.cookies
rm -f "$VOTER_JAR"
mirror_vote() {  # $1 = awardid, $2 = JSON list of racerids
    curl -s -b "$VOTER_JAR" -c "$VOTER_JAR" --data-urlencode "action=vote.cast" \
         --data-urlencode "awardid=$1" --data-urlencode "votes=$2" "$MIRROR_URL/action.php"
}
curl_postj action.php "action=award.edit&awardid=1&ballot_depth=1" | check_jsuccess
curl_postj action.php "action=ballot.open&state=open" | check_jsuccess
agent --once || test_fails "ballot --once failed"
[ "`mirror_db "SELECT itemvalue FROM RaceInfo WHERE itemkey = 'balloting'"`" = open ] \
    || test_fails "balloting did not reach the mirror"
[ "`mirror_db 'SELECT COUNT(*) FROM BallotAwards'`" = 1 ] || test_fails "BallotAwards did not reach the mirror"

# Query needs the token
curl -s "$MIRROR_URL/action.php?query=mirror.votes" | check_jfailure
curl -s -H "X-Derby-Mirror-Token: wrong" "$MIRROR_URL/action.php?query=mirror.votes" | check_jfailure

mirror_vote 1 '[3]' | check_jsuccess
agent --once || test_fails "vote pull --once failed"
[ "`venue_db 'SELECT COUNT(*) FROM Votes'`" = 1 ] || test_fails "venue should have 1 vote"
[ "`venue_db 'SELECT racerid FROM Votes'`" = 3 ] || test_fails "venue vote should be for racer 3"
[ "`venue_db 'SELECT COUNT(*) FROM Voters'`" = 1 ] || test_fails "venue should have 1 voter"
[ "`venue_db "SELECT itemvalue FROM RaceInfo WHERE itemkey = 'mirror-public-url'"`" = "$MIRROR_URL" ] \
    || test_fails "mirror-public-url not written to the venue"

# A second round changes nothing (no duplicate voters or votes)
agent --once || test_fails "idle vote --once failed"
[ "`venue_db 'SELECT COUNT(*) FROM Votes'`" = 1 ] || test_fails "repeat pull duplicated votes"
[ "`venue_db 'SELECT COUNT(*) FROM Voters'`" = 1 ] || test_fails "repeat pull duplicated voters"

# The same voter changes their mind: the venue has only the new choice
mirror_vote 1 '[5]' | check_jsuccess
agent --once || test_fails "re-vote --once failed"
[ "`venue_db 'SELECT group_concat(racerid) FROM Votes'`" = 5 ] \
    || test_fails "venue votes after re-vote: `venue_db 'SELECT group_concat(racerid) FROM Votes'`"
[ "`venue_db 'SELECT COUNT(*) FROM Voters'`" = 1 ] || test_fails "re-vote duplicated the voter"

# The mirror database is lost and re-created empty: the venue keeps its votes
# and everything is re-pushed
pgrep -f "^php .*-S 127.0.0.1:8772 " | xargs -r kill
sleep 0.5
rm -f "$MIRROR_DB"
(cd "$HERE/../website" && DERBYNET_CONFIG_DIR="$T/mirror" \
    nohup php -d auto_prepend_file="$HERE/mirror-env.php" -S 127.0.0.1:8772 -t "$HERE/../website" >"$T/mirror.log" 2>&1 &)
for i in $(seq 50); do curl -s -o /dev/null "$MIRROR_URL/" && break; sleep 0.1; done
agent --once --force-all || test_fails "force-all after mirror loss failed"
[ "`mirror_db 'SELECT COUNT(*) FROM RegistrationInfo'`" -gt 0 ] || test_fails "mirror not repopulated"
[ "`venue_db 'SELECT COUNT(*) FROM Votes'`" = 1 ] || test_fails "venue lost votes when the mirror was reset"
[ "`venue_db 'SELECT racerid FROM Votes'`" = 5 ] || test_fails "venue vote changed when the mirror was reset"

# Venue votes for an award that isn't on the ballot aren't counted
JUDGE_COOKIES=$AGENT_DIR/judge.cookies
ballot_results() {
    ( COOKIES_CURL="$JUDGE_COOKIES"
      user_login_crew 2>/dev/null
      curl_getj "action.php?query=ballot.results" )
}
venue_db "INSERT INTO Voters(ballotid, identifier) VALUES(1, 'stray-voter');
          INSERT INTO Votes(awardid, racerid, voterid)
            VALUES(99, 4, (SELECT voterid FROM Voters WHERE identifier = 'stray-voter'))"
venue_db "INSERT INTO Awards(awardid, awardname, awardtypeid, classid, rankid, racerid, sort)
            VALUES(99, 'Off Ballot', 1, 0, 0, 0, 99)" 2>/dev/null || true
[ "`ballot_results | jq '[.awards[] | select(.awardid == 99)] | length'`" = 0 ] \
    || test_fails "ballot.results counted votes for an award not on the ballot"
[ "`ballot_results | jq '[.awards[] | select(.awardid == 1)] | length'`" = 1 ] \
    || test_fails "ballot.results lost the award on the ballot"
venue_db "DELETE FROM Votes WHERE awardid = 99; DELETE FROM Voters WHERE identifier = 'stray-voter'; DELETE FROM Awards WHERE awardid = 99"

# Venue vote.php redirects to the mirror once mirror-public-url is set
code=`curl -s -o /dev/null -w '%{http_code} %{redirect_url}' "$VENUE_URL/vote.php"`
[ "$code" = "302 $MIRROR_URL/vote.php" ] || test_fails "venue vote.php redirect: $code"
code=`curl -s -o /dev/null -w '%{http_code}' "$MIRROR_URL/vote.php"`
[ "$code" = 200 ] || test_fails "mirror vote.php should not redirect: $code"

# --clear-votes: mirror first, then the venue
agent --clear-votes || test_fails "--clear-votes failed"
[ "`mirror_db 'SELECT COUNT(*) FROM Votes'`" = 0 ] || test_fails "mirror votes not cleared"
[ "`mirror_db 'SELECT COUNT(*) FROM Voters'`" = 0 ] || test_fails "mirror voters not cleared"
[ "`venue_db 'SELECT COUNT(*) FROM Votes'`" = 0 ] || test_fails "venue votes not cleared"
[ "`venue_db 'SELECT COUNT(*) FROM Voters'`" = 0 ] || test_fails "venue voters not cleared"

# A round and --clear-votes can't overlap: while another holder has the lock,
# both wait for it.
LOCK=$AGENT_DIR/state/derby-mirror.lock
for cmd in "--once" "--clear-votes"; do
    flock "$LOCK" sleep 3 &
    sleep 0.5
    start=$(date +%s%N)
    agent $cmd || test_fails "$cmd failed while waiting for the lock"
    elapsed_ms=$(( ($(date +%s%N) - start) / 1000000 ))
    wait
    [ "$elapsed_ms" -ge 2000 ] || test_fails "$cmd did not wait for the lock (took $elapsed_ms ms)"
done
mirror_vote 1 '[7]' | check_jsuccess
agent --once || test_fails "vote --once after lock test failed"

# --clear-votes with the mirror unreachable leaves the venue alone
mirror_vote 1 '[7]' | check_jsuccess
agent --once || test_fails "vote --once before failing clear failed"
[ "`venue_db 'SELECT COUNT(*) FROM Votes'`" = 1 ] || test_fails "venue should have the new vote"
if php "$AGENT" --config "$AGENT_DIR/bad.conf" --clear-votes; then
    test_fails "--clear-votes with a wrong token should fail"
fi
[ "`venue_db 'SELECT COUNT(*) FROM Votes'`" = 1 ] || test_fails "venue votes cleared although the mirror refused"
agent --clear-votes || test_fails "second --clear-votes failed"

echo "test-mirror-sync: OK"
