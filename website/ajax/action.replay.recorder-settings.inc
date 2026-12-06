<?php
// $_POST['settings'] - JSON object, a partial camera settings object
// $_POST['save'] - 0/1: whether the recorder should write the settings to disk
// $_POST['command'] - rescan | test (instead of settings)
//
// Sends the request to the replay recorder add-on over the websocket trigger
// port (so the recorder sees it as trusted).

require_once('inc/replay.inc');

function recorder_control($msg) {
  $msg['url'] = read_raceinfo('_websocket_url');
  $msg['topic'] = 'replay-recorder-control';
  return maybe_send_ws_trigger($msg);
}

if (have_permission(SET_UP_PERMISSION)) {
  if (!read_raceinfo('_ws_trigger_port')) {
    json_failure('no-trigger-port', 'No websocket trigger port is configured.');
  } else if (isset($_POST['command'])) {
    $command = $_POST['command'];
    if ($command === 'rescan') {
      if (recorder_control(array('type' => 'rescan'))) {
        json_success();
      } else {
        json_failure('send-failed', 'Could not reach the websocket server.');
      }
    } else if ($command === 'test') {
      if (send_replay_TEST()) {
        json_success();
      } else {
        json_failure('send-failed', 'Could not send the test command.');
      }
    } else {
      json_failure('bad-command', 'Unrecognized command.');
    }
  } else {
    $raw = isset($_POST['settings']) ? $_POST['settings'] : '';
    $settings = is_string($raw) && strlen($raw) <= 65536 ? json_decode($raw, true) : null;
    if (!is_array($settings) || (count($settings) > 0 && array_keys($settings) === range(0, count($settings) - 1))) {
      json_failure('bad-settings', 'Settings must be a JSON object.');
    } else if (recorder_control(array('type' => 'settings',
                                      'settings' => count($settings) ? $settings : new stdClass(),
                                      'save' => !empty($_POST['save']) && $_POST['save'] !== '0' ? 1 : 0))) {
      json_success();
    } else {
      json_failure('send-failed', 'Could not reach the websocket server.');
    }
  }
} else {
  json_not_authorized();
}
?>
