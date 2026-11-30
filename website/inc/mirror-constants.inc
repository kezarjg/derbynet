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

// The only queries a mirror answers: the ones the public pages below use (the
// "poll" family for now racing, on deck and results by racer, ballot.get and
// settings.list for vote.php, award.current and slide.next for the kiosks and
// slideshow) plus mirror.votes, which checks the token itself.  Each maps to
// the GET parameters it requires exactly (vote.js only ever asks
// settings.list for "balloting"; anything else, e.g. ballot_password, is
// refused).  Every other query gets json_not_authorized().
define('MIRROR_PUBLIC_QUERIES',
       array('poll' => array(),
             'poll.results' => array(),
             'ballot.get' => array(),
             'settings.list' => array('key' => 'balloting'),
             'award.current' => array(),
             'slide.next' => array(),
             'mirror.votes' => array()));

// The only PHP pages a mirror serves (by script file name): what index.php
// offers an anonymous visitor, plus what those pages load (slide.php and
// image.php for the slideshow and kiosks, photo.php for racer and car photos).
// standings.php still needs the release switch; kiosk.php only serves an
// explicit kiosks/ page (no kiosk registration).  Everything else gets a 403.
define('MIRROR_PUBLIC_PAGES',
       array('index.php', 'racer-results.php', 'ondeck.php', 'vote.php',
             'standings.php', 'kiosk.php', 'slideshow.php', 'slide.php',
             'image.php', 'photo.php', 'action.php'));
?>
