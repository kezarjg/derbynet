<?php
// Mirror mode only: replace whole tables with the venue's copies.
//
// $_POST['payload'] is JSON:
//   {"tables": [{"table": T, "columns": [...], "rows": [[...], ...]}, ...],
//    "raceinfo": {key: value or null, ...},
//    "photo_dirs": {"racers": <venue path>, "cars": <venue path>}}
//
// Requires the X-Derby-Mirror-Token header.  Only tables in MIRROR_TABLES and
// RaceInfo keys in MIRROR_RACEINFO_KEYS are touched; a key sent as null is
// deleted (the venue no longer has it).  Voters and Votes are never replaced;
// Votes for awards no longer on the ballot are removed.
//
// The response carries "instance": this mirror database's random id (RaceInfo
// MIRROR_INSTANCE_KEY, made when the schema is built, never set by the venue).
// When it changes, the venue's agent knows the mirror lost its data and
// re-sends everything.

require_once('inc/mirror.inc');
require_once('inc/sql-script.inc');
require_once('inc/schema_version.inc');

// Directory under which this mirror keeps its own photos.
function mirror_photo_base_dir() {
  if (!empty($_SERVER['DERBYNET_DATA_DIR'])) {
    return rtrim($_SERVER['DERBYNET_DATA_DIR'], '/\\');
  }
  return isset($_SERVER['DERBYNET_CONFIG_DIR']) ? rtrim($_SERVER['DERBYNET_CONFIG_DIR'], '/\\') : 'local';
}

// Swap the venue's directory prefix for the mirror's.  A path that doesn't sit
// under the venue directory (or tries to climb out of it) keeps only its base
// name, so nothing ever points outside the mirror's own directory.
function mirror_rewrite_photo_path($path, $venue_dir, $mirror_dir) {
  if ($path === null || $path === '') {
    return $path;
  }
  $path = str_replace('\\', '/', $path);
  $venue_dir = rtrim(str_replace('\\', '/', $venue_dir), '/');
  if ($venue_dir !== '' && strpos($path, $venue_dir.'/') === 0) {
    $rest = substr($path, strlen($venue_dir) + 1);
    if (strpos('/'.$rest.'/', '/../') === false) {
      return rtrim($mirror_dir, '/').'/'.$rest;
    }
  }
  return rtrim($mirror_dir, '/').'/'.basename($path);
}

function mirror_table_columns($table) {
  global $db;
  $rs = $db->query('SELECT * FROM '.$table.' LIMIT 0');
  $cols = array();
  for ($i = 0; $i < $rs->columnCount(); ++$i) {
    $meta = $rs->getColumnMeta($i);
    $cols[] = $meta['name'];
  }
  return $cols;
}

if (!mirror_token_ok()) {
  json_not_authorized();
} else {
  $payload = json_decode(@$_POST['payload'], true);
  if (!is_array($payload)) {
    json_failure('badpayload', 'payload is not valid JSON.');
  } else {
    $ok = true;

    // If the mirror database is empty (e.g., deleted), build the schema.
    try {
      $have_schema = read_single_value("SELECT COUNT(*) FROM RaceInfo WHERE itemkey = 'schema'") > 0;
    } catch (PDOException $p) {
      $have_schema = false;
    }
    if (!$have_schema) {
      list($ok, $executed) = run_sql_script('schema');
      if ($ok) {
        list($ok, $executed) = run_sql_script('update-schema');
      }
      if ($ok) {
        write_raceinfo('photo-directory', mirror_photo_base_dir().'/racers');
        write_raceinfo('car-photo-directory', mirror_photo_base_dir().'/cars');
      }
    }
    // (Also for a mirror database made before instance ids existed.)
    if ($ok && !read_raceinfo(MIRROR_INSTANCE_KEY)) {
      write_raceinfo(MIRROR_INSTANCE_KEY, bin2hex(random_bytes(16)));
    }
    // Directories are only (re)established when missing; the venue never
    // supplies the mirror's own directories.
    if ($ok && !read_raceinfo('photo-directory')) {
      write_raceinfo('photo-directory', mirror_photo_base_dir().'/racers');
    }
    if ($ok && !read_raceinfo('car-photo-directory')) {
      write_raceinfo('car-photo-directory', mirror_photo_base_dir().'/cars');
    }

    if (!$ok) {
      json_failure('mirror-schema', 'Could not create the mirror schema.');
    } else {
      $mirror_racers = read_raceinfo('photo-directory');
      $mirror_cars = read_raceinfo('car-photo-directory');
      $venue_dirs = isset($payload['photo_dirs']) && is_array($payload['photo_dirs'])
                  ? $payload['photo_dirs'] : array();
      $venue_racers = isset($venue_dirs['racers']) ? (string) $venue_dirs['racers'] : '';
      $venue_cars = isset($venue_dirs['cars']) ? (string) $venue_dirs['cars'] : '';

      $replaced = array();
      try {
        $db->beginTransaction();

        $raceinfo = isset($payload['raceinfo']) && is_array($payload['raceinfo']) ? $payload['raceinfo'] : array();
        // Winners are blanked unless results are released, whether by this
        // payload or already on the mirror.  The venue blanks too; the mirror
        // doesn't rely on that.
        if (array_key_exists('mirror-release-results', $raceinfo)) {
          // Same truthiness as read_raceinfo_boolean, which the standings
          // gate uses once the value is stored.
          $released = $raceinfo['mirror-release-results'] ? true : false;
        } else {
          $released = mirror_results_released();
        }

        $tables = isset($payload['tables']) && is_array($payload['tables']) ? $payload['tables'] : array();
        foreach ($tables as $t) {
          $table = isset($t['table']) ? $t['table'] : '';
          if (!in_array($table, MIRROR_TABLES, true)) {
            continue;
          }
          $mirror_columns = mirror_table_columns($table);
          $sent_columns = isset($t['columns']) && is_array($t['columns']) ? $t['columns'] : array();
          // Positions in each row of the columns this mirror also has
          $use = array();
          foreach ($sent_columns as $pos => $name) {
            if (in_array($name, $mirror_columns, true)) {
              $use[$pos] = $name;
            }
          }

          $db->exec('DELETE FROM '.$table);
          $count = 0;
          if (count($use) > 0) {
            $stmt = $db->prepare('INSERT INTO '.$table.'('.implode(', ', $use).') VALUES('
                                 .implode(', ', array_fill(0, count($use), '?')).')');
            $rows = isset($t['rows']) && is_array($t['rows']) ? $t['rows'] : array();
            foreach ($rows as $row) {
              $values = array();
              foreach ($use as $pos => $name) {
                $v = isset($row[$pos]) ? $row[$pos] : null;
                if ($table == 'Awards' && $name == 'racerid' && !$released) {
                  $v = 0;
                }
                if ($table == 'RegistrationInfo' && $name == 'imagefile') {
                  $v = mirror_rewrite_photo_path($v, $venue_racers, $mirror_racers);
                } else if ($table == 'RegistrationInfo' && $name == 'carphoto') {
                  $v = mirror_rewrite_photo_path($v, $venue_cars, $mirror_cars);
                }
                $values[] = $v;
              }
              $stmt->execute($values);
              ++$count;
            }
          }
          $replaced[$table] = $count;

          if ($table == 'BallotAwards') {
            $db->exec('DELETE FROM Votes WHERE awardid NOT IN (SELECT awardid FROM BallotAwards)');
          }
        }

        foreach ($raceinfo as $key => $value) {
          if (!in_array($key, MIRROR_RACEINFO_KEYS, true)) {
            continue;
          }
          if ($value === null) {
            delete_from_raceinfo($key);
          } else {
            write_raceinfo($key, $value);
          }
        }

        // Whatever tables this payload carried, stored winners are blanked
        // while results are unreleased.
        if (!$released) {
          $db->exec('UPDATE Awards SET racerid = 0 WHERE racerid <> 0');
        }

        $db->commit();
        json_success();
        json_out('replaced', $replaced);
        json_out('instance', (string) read_raceinfo(MIRROR_INSTANCE_KEY, ''));
      } catch (PDOException $p) {
        if ($db->inTransaction()) {
          $db->rollBack();
        }
        json_failure('mirror-put', 'mirror.put failed: '.$p->getMessage());
      }
    }
  }
}
?>
