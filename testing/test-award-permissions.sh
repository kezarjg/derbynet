#! /bin/bash

# Vote tallies (query.ballot.results) and award winners (query.award.list)
# must not be readable without an appropriate role.

BASE_URL=$1
set -e -E -o pipefail
source `dirname $0`/common.sh

user_login_coordinator

RESET_SOURCE=award-permissions `dirname $0`/reset-database.sh "$BASE_URL"
`dirname $0`/import-roster.sh "$BASE_URL"
curl_postj action.php "action=racer.bulk&what=checkin&who=all" | check_jsuccess
curl_postj action.php "action=award.import&awardname=Best%20in%20Show&awardtype=Design%20Trophy" | check_jsuccess
curl_postj action.php "action=award.edit&awardid=1&ballot_depth=1" | check_jsuccess
curl_postj action.php "action=ballot.open&state=open" | check_jsuccess

# An anonymous voter casts a vote
rm -f $COOKIES_CURL
curl_postj action.php "action=vote.cast&awardid=1&votes=[16]" | check_jsuccess

# Still anonymous: neither the tally nor the award list (with winners) is visible
curl_getj "action.php?query=ballot.results" | check_jfailure
curl_getj "action.php?query=award.list" | check_jfailure

# Roles without judging/award permissions are refused too
user_login_timer
curl_getj "action.php?query=ballot.results" | check_jfailure
curl_getj "action.php?query=award.list" | check_jfailure

user_login_photo
curl_getj "action.php?query=ballot.results" | check_jfailure
curl_getj "action.php?query=award.list" | check_jfailure

# Race crew (judging) can see both.  (Queries return data, not an
# "outcome": success, so check the data itself.)
user_login_crew
curl_getj "action.php?query=ballot.results" | \
    jq '.awards | .[0].candidates | .[0].score' | expect_eq 1
curl_getj "action.php?query=award.list" | jq '.awards | length' | expect_eq 1

# The coordinator can see both
user_login_coordinator
curl_getj "action.php?query=ballot.results" | jq '.awards | length' | expect_eq 1
curl_getj "action.php?query=award.list" | jq '.awards | length' | expect_eq 1
