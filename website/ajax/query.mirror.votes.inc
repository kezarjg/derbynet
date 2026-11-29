<?php
// Mirror mode only: every voter and vote cast on this mirror, for the venue's
// sync agent.  Requires the X-Derby-Mirror-Token header.
//
//   {"voters": [{"identifier", "when_cast"}, ...],
//    "votes":  [{"identifier", "awardid", "racerid"}, ...]}
//
// Voter ids differ between mirror and venue, so voters are identified by the
// session identifier alone.

require_once('inc/mirror.inc');

if (!mirror_token_ok()) {
  json_not_authorized();
} else {
  $voters = array();
  foreach ($db->query('SELECT identifier, when_cast FROM Voters ORDER BY voterid',
                      PDO::FETCH_ASSOC) as $row) {
    $voters[] = $row;
  }
  $votes = array();
  foreach ($db->query('SELECT identifier, awardid, racerid'
                      .' FROM Votes INNER JOIN Voters ON Votes.voterid = Voters.voterid'
                      .' ORDER BY Votes.voteid',
                      PDO::FETCH_ASSOC) as $row) {
    $votes[] = $row;
  }
  json_out('voters', $voters);
  json_out('votes', $votes);
}
