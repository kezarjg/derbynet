<?php
// Reads or writes one RaceInfo value in DerbyNet's active event database.
//
//   php raceinfo.php get KEY          prints the value (exit 1 if there is none)
//   php raceinfo.php set KEY VALUE
//   php raceinfo.php delete KEY
//   php raceinfo.php test             send DerbyNet's test replay (the TEST command
//                                     the setup page's button sends); exit 3 if
//                                     DerbyNet dropped it (no replay connected),
//                                     4 if it only queued it for polling pages
//                                     (the WebSocket trigger port is unset or
//                                     ws-server is down), so the recorder never
//                                     got it
//
// The active database is whatever <config dir>/config-database.inc opens, so
// this works for any database type DerbyNet supports.  Environment:
//   DERBYNET_WEBSITE_DIR  DerbyNet's website directory (/var/www/html/derbynet)
//   DERBYNET_CONFIG_DIR   its config directory (default <website>/local)
// Exit status 2 means the database could not be opened or the request failed.

if (PHP_SAPI != 'cli') {
  http_response_code(404);
  exit(0);
}

function fail($msg) {
  fwrite(STDERR, "raceinfo.php: $msg\n");
  exit(2);
}

$args = array_slice($argv, 1);
$op = isset($args[0]) ? $args[0] : '';
if (!(($op == 'get' && count($args) == 2) || ($op == 'set' && count($args) == 3) ||
      ($op == 'delete' && count($args) == 2) || ($op == 'test' && count($args) == 1))) {
  fwrite(STDERR, "usage: php raceinfo.php get KEY | set KEY VALUE | delete KEY | test\n");
  exit(2);
}

$website = getenv('DERBYNET_WEBSITE_DIR');
if ($website === false || $website === '') {
  $website = '/var/www/html/derbynet';
}
if (!@chdir($website)) {
  fail("cannot change to website directory $website");
}
set_include_path($website.PATH_SEPARATOR.get_include_path());
$configdir = getenv('DERBYNET_CONFIG_DIR');
if ($configdir !== false && $configdir !== '') {
  $_SERVER['DERBYNET_CONFIG_DIR'] = $configdir;
} else {
  unset($_SERVER['DERBYNET_CONFIG_DIR']);
  $configdir = 'local';
}

// inc/data.inc redirects to the setup page (and exits quietly) when there's no
// database, so check first.
function probe_db($configdir) {
  try {
    @include($configdir.DIRECTORY_SEPARATOR.'config-database.inc');
  } catch (Throwable $e) {
    fail('cannot open the database: '.$e->getMessage());
  }
  return isset($db) && ($db instanceof PDO);
}
if (!probe_db($configdir)) {
  fail("$configdir/config-database.inc did not provide a database");
}

try {
  require_once('inc/data.inc');
  if ($dbtype == 'sqlite') {
    // Wait out a brief lock held by the web server.
    $db->exec('PRAGMA busy_timeout = 5000');
  }
  if ($op == 'test') {
    // Some includes look at the request; there isn't one from the CLI.
    $_SERVER['REQUEST_METHOD'] = 'GET';
    require_once('inc/replay.inc');
    if (!send_replay_TEST($how)) {
      fwrite(STDERR, "raceinfo.php: DerbyNet did not send the test replay"
             ." (no replay connected: is the recorder running?)\n");
      exit(3);
    }
    if ($how !== 'websocket') {
      fwrite(STDERR, "raceinfo.php: DerbyNet queued the test replay for polling replay pages"
             ." instead of sending it over the WebSocket, so the recorder did not get it"
             ." (is derbynet-replay-ws running, and _ws_trigger_port set?)\n");
      exit(4);
    }
    exit(0);
  }
  $key = $args[1];
  if ($op == 'get') {
    $value = read_raceinfo($key, null);
    if ($value === null) {
      exit(1);
    }
    echo $value;
  } else if ($op == 'set') {
    write_raceinfo($key, $args[2]);
  } else {
    delete_from_raceinfo($key);
  }
} catch (Throwable $e) {
  fail($e->getMessage());
}
exit(0);
?>
