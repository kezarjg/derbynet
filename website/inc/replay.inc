<?php

// replay_last_contact

// replay_state:
define('REPLAY_NOT_CONNECTED', 1);
define('REPLAY_CONNECTED', 2);  // See replay_last_contact.
define('REPLAY_TROUBLE', 3);   // See replay_trouble value

// replay_reported - see $status_array, below.
define('REPLAY_REPORTED_PLAYING', 2);

// A registration request causes a HELLO message to be sent, and the state
// becomes either CONNECTED or TROUBLE depending on the outcome.

// replay_last_contact gets updated with successful message sent.  replay_trouble
// gets set to the error message for an unsuccessful message send.

// REPLAY_CONNECTED or REPLAY_TROUBLE become REPLAY_NOT_CONNECTED if
// REPLAY_TIMEOUT_LIMIT passes since replay_last_contact.
//
// REPLAY_TROUBLE causes message sends to be ignored (except re-registration
// attempts).  Re-registration attempt also sets replay_last_contact.


require_once('inc/data.inc');
require_once('inc/ws-trigger.inc');

define('REPLAY_TIMEOUT_LIMIT', 10);

function get_replay() {
  $state = read_raceinfo('replay_state', REPLAY_NOT_CONNECTED);
  $reported_status = read_raceinfo('replay_reported', 0);
  $last_contact = read_raceinfo('replay_last_contact', 0);
  if ($last_contact + REPLAY_TIMEOUT_LIMIT < time()) {
    $state = REPLAY_NOT_CONNECTED;
  }
  $trouble = read_raceinfo('replay_trouble');

  $status_array = array(
         0 => 'Ready',
         1 => 'Recording',
         2 => 'Playing',
         -1 => 'Connecting...',
         -2 => 'No video source chosen',
         -3 => 'No audio source chosen',
         -4 => 'Recording error');

  return array('state' => $state,
               'status' => $reported_status,
               'reported_status' => $status_array[$reported_status],
               'last_contact' => $last_contact,
               'trouble' => $trouble);
}

// The recorder's latest report (cameras, formats, controls, settings...) is too
// big for a RaceInfo value, so it lives in a file in the event's data directory
// ($homedir), or the system temp directory if there isn't one.
function recorder_report_path() {
  global $homedir;
  $dir = (isset($homedir) && is_dir($homedir) && is_writable($homedir)) ? $homedir : sys_get_temp_dir();
  return $dir.DIRECTORY_SEPARATOR.'replay-recorder-report.json';
}

// Returns the last report from the recorder as an array, or null if there isn't
// one (or it's unreadable).
function read_recorder_report() {
  $json = @file_get_contents(recorder_report_path());
  if ($json === false) {
    return null;
  }
  $report = json_decode($json, true);
  return is_array($report) ? $report : null;
}

// Atomically replaces the stored report.  Returns false (and logs) on failure.
function write_recorder_report($report) {
  $path = recorder_report_path();
  $tmp = @tempnam(dirname($path), 'rpt');
  if ($tmp === false) {
    error_log("write_recorder_report: cannot create temp file in ".dirname($path));
    return false;
  }
  if (file_put_contents($tmp, json_encode($report)) === false) {
    error_log("write_recorder_report: cannot write $tmp");
    @unlink($tmp);
    return false;
  }
  @chmod($tmp, 0644);
  if (!@rename($tmp, $path)) {
    error_log("write_recorder_report: cannot rename $tmp to $path");
    @unlink($tmp);
    return false;
  }
  return true;
}

// Returns true if the command was sent or queued.  If $how is passed, it is set
// to 'websocket' (sent over the trigger port), 'queued' (left for polling
// replay pages to collect) or null (dropped).
function send_replay_message($cmd, &$how = null) {
  global $homedir;
  global $db;
  $how = null;
  $replay = get_replay();
  // Trouble only affects what the coordinator sees.  When commands go out over
  // the websocket trigger port, there's no queue for a troubled replay to drain,
  // so they're still sent.
  if ($replay['state'] == REPLAY_CONNECTED ||
      ($replay['state'] == REPLAY_TROUBLE && read_raceinfo('_ws_trigger_port'))) {
    if (maybe_send_ws_trigger(array('url' => read_raceinfo('_websocket_url'),
                                    'topic' => 'replay-commands',
                                    'type' => 'replay-cmd',
                                    'cmd' => $cmd))) {
      // Prefer the websocket if it's available
      $how = 'websocket';
    } else if (isset($homedir) && is_dir($homedir) && is_writable($homedir)) {
      $fp = fopen($homedir.DIRECTORY_SEPARATOR.'replay_queue', 'c+');
      try {
        if (flock($fp, LOCK_EX)) {
          if (fseek($fp, 0, SEEK_END) == 0) {
            fwrite($fp, $cmd."\n");
          }
        }
      } finally {
        fclose($fp);
      }
    } else {
      // TODO: The trouble here is that the RaceInfo table's ItemValue may not be
      // long enough for what we need, including file names
      try {
        if ($db->beginTransaction()) {
          try {
            write_raceinfo('replay_queue', read_raceinfo('replay_queue', '').$cmd."\n");
            $db->commit();
          } catch (PDOException $e) {
            $db->rollBack();
            error_log("send_replay_message: transaction rolled back: ".$e->getMessage());
          }
        } else {
          error_log("send_replay_message: beginTransaction returns false");
        }
      } catch (PDOException $e) {
        error_log("send_replay_message: beginTransaction throws ".$e->getMessage());
      }
      try {
        $db->setAttribute(PDO::ATTR_AUTOCOMMIT, true);
      } catch (PDOException $e) {
        error_log("send_replay_message: set autocommit throws ".$e->getMessage());
      }
    }
    if ($how === null) {
      $how = 'queued';
    }
    return true;
  } else {
    return false;
  }
}

function drain_queue() {
  global $homedir;
  global $db;
  $queue = '';
  if (isset($homedir) && is_dir($homedir) && is_writable($homedir)) {
    $fp = fopen($homedir.DIRECTORY_SEPARATOR.'replay_queue', 'c+');
    try {
      if (flock($fp, LOCK_EX)) {
        $queue = stream_get_contents($fp);
        ftruncate($fp, 0);
      }
    } finally {
      fclose($fp);
    }
  } else {
    $db->beginTransaction();
    $queue = read_raceinfo('replay_queue');
    write_raceinfo('replay_queue', '');
    $db->commit();
    try {
      $db->setAttribute(PDO::ATTR_AUTOCOMMIT, true);
    } catch (PDOException $p) {
    }
  }

  return array_filter(explode("\n", $queue), 'not_empty_string');
}

// $how: see send_replay_message.
function send_replay_TEST(&$how = null) {
  // test <skipback_seconds> <repeat> <rate>
  $skipback = read_raceinfo('replay-skipback', '4000');

  // If skipback is 0 ("Entire race"), use 10 seconds (covers DNF timeout)
  if ($skipback == 0 || $skipback == '0') {
    $skipback = 10000;
  }

  $num_showings = read_raceinfo('replay-num-showings', '2');
  $rate = read_raceinfo('replay-rate', '50');
  return send_replay_message("TEST ".$skipback." ".$num_showings." ".$rate, $how);
}

// "START video_name_root  -- start recording video\r\n"
function send_replay_START(&$current) {
  send_replay_message("START ".@$current['class']
                      .'_Round'.@$current['round']
                      .'_Heat'.sprintf("%02d", @$current['heat']));
}

// "REPLAY skipback showings rate  -- stop recording if recording; playback\r\n"
// Uses the configured replay-skipback setting.
// If replay-skipback is 0 ("Entire race"), calculate from race results if available.
// If $results is provided (array of {time, place} from parse_heat_results),
// calculate skipback from the longest finish time to capture the entire race.
function send_replay_REPLAY($results = null) {
  $skipback = read_raceinfo('replay-skipback', '4000');

  // If skipback is 0 ("Entire race"), calculate from results or use 10s default
  if ($skipback == 0 || $skipback == '0') {
    $skipback = 10000;  // Default for entire race (covers DNF timeout)

    // If results are available, calculate skipback from longest finish time
    if ($results !== null) {
      $max_time_ms = 0;
      $dnf_threshold = 9.0; // Times at or above this are considered DNFs
      
      foreach ($results as $result) {
        if (isset($result['time'])) {
          $time_sec = floatval($result['time']);
          // Exclude DNF times which are typically >= 9.0 seconds
          // Normal race times are usually under 5 seconds for typical tracks
          if ($time_sec < $dnf_threshold) {
            $time_ms = $time_sec * 1000;
            $max_time_ms = max($max_time_ms, $time_ms);
          }
        }
      }
      
      if ($max_time_ms > 0) {
        // Add 1000ms margin for pre-start moment and post-finish celebration
        $skipback = intval($max_time_ms) + 1000;
      } else {
        // If all results are DNF or invalid, fallback to default
        $skipback = 10000; // 10 seconds default
      }
    }
  } else {
    // Standard processing when skipback is explicitly set
      // Add 500ms margin for pre-start moment
      $skipback = intval($skipback) + 500;
  }

  $num_showings = read_raceinfo('replay-num-showings', '2');
  $rate = read_raceinfo('replay-rate', '50');
  send_replay_message("REPLAY ".$skipback." ".$num_showings." ".$rate);
}

// Returns the full path of the .mp4 clip named $file in the video-directory, or
// false.  $file must be a plain file name: no path separators, no "..", no NUL
// or control characters, no leading dot, and a .mp4 extension.  The resolved
// path must lie directly inside the video directory.
function replay_clip_path($file) {
  if (!is_string($file) || $file === '' || strlen($file) > 255 ||
      preg_match('/[\x00-\x1f\x7f\/\\\\]/', $file) ||
      $file[0] == '.' ||
      strtolower(substr($file, -4)) !== '.mp4') {
    return false;
  }
  $dir = read_raceinfo('video-directory');
  if (!is_string($dir) || $dir === '') {
    return false;
  }
  $real_dir = realpath($dir);
  if ($real_dir === false || !is_dir($real_dir)) {
    return false;
  }
  $real = realpath($real_dir.DIRECTORY_SEPARATOR.$file);
  if ($real === false || !is_file($real) || !is_readable($real) ||
      dirname($real) !== $real_dir) {
    return false;
  }
  return $real;
}

// "PLAY_CLIP url showings rate  -- play the recorded clip at url (relative to
// the site root).  $file is a clip name that passed replay_clip_path.
// onn TV sticks can only show about 30 fps smoothly, so when the replay rate is
// above 25 percent the 60 fps copy (<name>_60fps.mp4), if there is one, is
// sent in place of the original.
// Returns true if the command was sent or queued, false if it was dropped (e.g.,
// no replay connected).  If $url is passed, it receives the clip url.
function send_replay_PLAY_CLIP($file, &$url = null) {
  $num_showings = read_raceinfo('replay-num-showings', '2');
  $rate = read_raceinfo('replay-rate', '50');
  $chosen = $file;
  if (is_numeric($rate) && floatval($rate) > 25 &&
      strtolower(substr($file, -9)) !== '_60fps.mp4') {
    $copy = substr($file, 0, -4).'_60fps.mp4';
    if (replay_clip_path($copy) !== false) {
      $chosen = $copy;
    }
  }
  $url = 'video.php/'.rawurlencode($chosen).'?t='.time();
  return send_replay_message("PLAY_CLIP $url $num_showings $rate");
}

// "CANCEL  -- cancel recording\r\n"
function send_replay_CANCEL() {
  send_replay_message("CANCEL");
}

// RACE_STARTS skipback showings rate -- induce a replay in replay-skipback less epsilon
function send_replay_RACE_STARTS() {
  $skipback = read_raceinfo('replay-skipback', '4000');

  // If skipback is 0 ("Entire race"), use 10 seconds (covers DNF timeout)
  if ($skipback == 0 || $skipback == '0') {
    $skipback = 10000;
  }

  $num_showings = read_raceinfo('replay-num-showings', '2');
  $rate = read_raceinfo('replay-rate', '50');
  send_replay_message("RACE_STARTS $skipback $num_showings $rate");
}

?>
