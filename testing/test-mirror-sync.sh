#! /bin/bash

# The venue sync agent (extras/venue/derby-mirror), part 1: pushing changed
# tables to the mirror.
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

echo "test-mirror-sync: OK"
