<?php

require_once('inc/replay.inc');

function json_replay() {
  $replay = get_replay();
  if ($replay['state'] == REPLAY_NOT_CONNECTED) {
    $msg = 'NOT CONNECTED';
    $icon = 'img/status/not_connected.png';
  } else if ($replay['state'] == REPLAY_CONNECTED) {
    $msg = $replay['reported_status'].' ('.(time() - $replay['last_contact']).' sec.)';
    $icon = 'img/status/ok.png';
    // The recorder add-on reports its frame rate and free disk space.
    $report = json_decode(read_raceinfo('replay-recorder-report', ''), true);
    if (is_array($report)) {
      $details = array();
      if (isset($report['fps']) && is_numeric($report['fps'])) {
        $details[] = round($report['fps']).' fps';
      }
      if (isset($report['free_bytes']) && is_numeric($report['free_bytes'])) {
        $details[] = round($report['free_bytes'] / 1e9, 1).' GB free';
      }
      if (count($details)) {
        $msg .= ' '.implode(', ', $details);
      }
    }
  } else {
    $msg = 'TROUBLE: '.$replay['trouble'];
    $icon = 'img/status/trouble.png';
  }
  return array(
    'last_contact' => $replay['last_contact'],
    'state' => $replay['state'],
    'icon' => $icon,
    'connected' => $replay['state'] != REPLAY_NOT_CONNECTED,
    'message' => $msg);
}

?>