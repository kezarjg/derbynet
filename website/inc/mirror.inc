<?php

// Mirror mode: this server is a read-only public copy of a venue server.  It is
// on when the file <config dir>/mirror-token exists; the trimmed contents of
// that file are the shared secret the venue's sync agent presents in the
// X-Derby-Mirror-Token header.

require_once('inc/permissions.inc');
require_once('inc/mirror-constants.inc');

// RaceInfo key holding this mirror database's random id (see
// action.mirror.put.inc).  Mirror-local: never in MIRROR_RACEINFO_KEYS.
define('MIRROR_INSTANCE_KEY', 'mirror-instance');

// The only actions a mirror accepts.  Queries stay readable.
define('MIRROR_ALLOWED_ACTIONS',
       array('vote.cast', 'mirror.put', 'mirror.photo', 'mirror.clear-votes'));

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

// $params: the request's GET parameters.  A query is allowed only if it's in
// MIRROR_PUBLIC_QUERIES and carries exactly the parameter values listed there.
function mirror_query_allowed($query, $params) {
  if (!is_string($query) || !array_key_exists($query, MIRROR_PUBLIC_QUERIES)) {
    return false;
  }
  foreach (MIRROR_PUBLIC_QUERIES[$query] as $name => $value) {
    if (!isset($params[$name]) || $params[$name] !== $value) {
      return false;
    }
  }
  return true;
}

// The file name of the page this request is running, e.g. "index.php": the
// first included file that sits in the website directory (a server's
// auto_prepend_file lives elsewhere).  Empty if there's none.
function mirror_current_page() {
  $website_dir = dirname(__DIR__);
  foreach (get_included_files() as $file) {
    if (dirname($file) == $website_dir) {
      return basename($file);
    }
  }
  return '';
}

// In mirror mode, refuse (403) any page not in MIRROR_PUBLIC_PAGES, and a
// kiosk.php request without an explicit page (which would register a kiosk).
// Called from inc/mirror-gate.inc.
function mirror_gate_page() {
  if (PHP_SAPI == 'cli' || !mirror_mode()) {
    return;
  }
  $page = mirror_current_page();
  if (in_array($page, MIRROR_PUBLIC_PAGES, true) &&
      ($page != 'kiosk.php' || isset($_GET['page']))) {
    return;
  }
  http_response_code(403);
  header('Content-Type: text/html; charset=utf-8');
  echo "<!DOCTYPE html>\n<html><head><title>Not available</title></head><body>\n"
      ."<h1>Not available</h1>\n"
      ."<p>This page isn't available on the public race site.  <a href=\"index.php\">Home</a></p>\n"
      ."</body></html>\n";
  exit(0);
}

// Permissions every request gets in mirror mode, regardless of role.
function mirror_force_permissions() {
  $_SESSION['role'] = '';
  $_SESSION['permissions'] = VIEW_RACE_RESULTS_PERMISSION |
                             (mirror_results_released() ? VIEW_AWARDS_PERMISSION : 0);
}
?>
