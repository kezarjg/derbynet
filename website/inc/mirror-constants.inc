<?php

// Mirror allowlists.  Kept free of side effects (no includes, no session or
// database code) so the venue sync agent (extras/venue/derby-mirror) can
// require this file from the command line.  Single source of truth.

// Tables the venue replaces wholesale on the mirror, in push order.
define('MIRROR_TABLES',
       array('Classes', 'Ranks', 'Partitions', 'ConstituentClasses',
             'RegistrationInfo', 'Rounds', 'Roster', 'RaceChart',
             'AwardTypes', 'Awards', 'BallotAwards'));

// The only RaceInfo keys the mirror accepts from the venue.  Never directory,
// timer, or replay keys.  The venue sync agent reads this list from here.
define('MIRROR_RACEINFO_KEYS',
       array('balloting', 'ballot_password', 'mirror-release-results',
             'scoring', 'lane_count', 'unused-lane-mask', 'reverse-lanes',
             'name-style', 'use-subgroups', 'partition-label',
             'supergroup-label', 'group-formation-rule', 'ClassID', 'RoundID',
             'Heat', 'NowRacingState', 'finish-formatting',
             'photos-on-now-racing', 'show-racer-photos-rr',
             'show-car-photos-rr', 'show-cars-on-deck', 'max-runs-per-car',
             'n-pack-trophies', 'n-den-trophies', 'n-rank-trophies',
             'one-trophy-per', 'track-length',
             // Read by the parent-facing standings, results and now-racing pages
             'drop-slowest', 'use-points', 'full-field-calc',
             'show-racer-photos', 'lane-colors', 'now-racing-linger-ms'));
?>
