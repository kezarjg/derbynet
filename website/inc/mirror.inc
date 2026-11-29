<?php

// Mirror mode: this server is a read-only public copy of a venue server.  It is
// on when the file <config dir>/mirror-token exists; the trimmed contents of
// that file are the shared secret the venue's sync agent presents in the
// X-Derby-Mirror-Token header.

require_once('inc/permissions.inc');

// The only actions a mirror accepts.  Queries stay readable.
define('MIRROR_ALLOWED_ACTIONS',
       array('vote.cast', 'mirror.put', 'mirror.photo', 'mirror.clear-votes'));

// Tables the venue replaces wholesale on the mirror, in push order.
define('MIRROR_TABLES',
       array('Classes', 'Ranks', 'Partitions', 'ConstituentClasses',
             'RegistrationInfo', 'Rounds', 'Roster', 'RaceChart',
             'AwardTypes', 'Awards', 'BallotAwards'));

// The only RaceInfo keys the mirror accepts from the venue.  Never directory,
// timer, or replay keys.  The sync agent on the venue side mirrors this list.
define('MIRROR_RACEINFO_KEYS',
       array('balloting', 'ballot_password', 'mirror-release-results',
             'scoring', 'lane_count', 'unused-lane-mask', 'reverse-lanes',
             'name-style', 'use-subgroups', 'partition-label',
             'supergroup-label', 'group-formation-rule', 'ClassID', 'RoundID',
             'Heat', 'NowRacingState', 'finish-formatting',
             'photos-on-now-racing', 'show-racer-photos-rr',
             'show-car-photos-rr', 'show-cars-on-deck', 'max-runs-per-car',
             'n-pack-trophies', 'n-den-trophies', 'n-rank-trophies',
             'one-trophy-per', 'track-length'));

function mirror_token_file() {
  $configdir = isset($_SERVER['DERBYNET_CONFIG_DIR']) ? $_SERVER['DERBYNET_CONFIG_DIR'] : 'local';
  return $configdir.DIRECTORY_SEPARATOR.'mirror-token';
}

function mirror_mode() {
  return file_exists(mirror_token_file());
}

// Empty string when not in mirror mode.
function mirror_token() {
  if (!mirror_mode()) {
    return '';
  }
  $token = @file_get_contents(mirror_token_file());
  return $token === false ? '' : trim($token);
}

// True only if mirror mode is on and the request carries the matching token.
function mirror_token_ok() {
  $token = mirror_token();
  if ($token === '' || !isset($_SERVER['HTTP_X_DERBY_MIRROR_TOKEN'])) {
    return false;
  }
  return hash_equals($token, $_SERVER['HTTP_X_DERBY_MIRROR_TOKEN']);
}

// Whether the venue has released standings and award winners to the mirror.
// False if there's no database (yet).
function mirror_results_released() {
  global $db;
  if (!isset($db) || !function_exists('read_raceinfo_boolean')) {
    return false;
  }
  try {
    return read_raceinfo_boolean('mirror-release-results');
  } catch (PDOException $p) {
    return false;
  }
}

function mirror_action_allowed($action) {
  return in_array($action, MIRROR_ALLOWED_ACTIONS, true);
}

// Permissions every request gets in mirror mode, regardless of role.
function mirror_force_permissions() {
  $_SESSION['role'] = '';
  $_SESSION['permissions'] = VIEW_RACE_RESULTS_PERMISSION |
                             (mirror_results_released() ? VIEW_AWARDS_PERMISSION : 0);
}
?>
