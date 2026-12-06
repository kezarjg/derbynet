<?php
// $_POST['report'] - JSON object from the replay recorder add-on:
//   state: ok|trouble, trouble: text, fps, free_bytes,
//   cameras: [{id, name, kind}], formats: [{width, height, fps: []}],
//   controls: {name: {min, max, value}}, settings: {...}, preview: bool
//
// Called by the recorder every couple of seconds.  Records the report, counts
// as contact from the replay, and returns what the recorder needs to know.

require_once('inc/replay.inc');

define('REPLAY_REPORT_MAX_BYTES', 65536);
define('REPLAY_PREVIEW_WANTED_SECONDS', 60);

if (have_permission(TIMER_MESSAGE_PERMISSION)) {
  $raw = isset($_POST['report']) ? $_POST['report'] : '';
  if (!is_string($raw) || $raw === '') {
    json_failure('bad-report', 'Missing report.');
  } else if (strlen($raw) > REPLAY_REPORT_MAX_BYTES) {
    json_failure('bad-report', 'Report is too large.');
  } else {
    $report = json_decode($raw, true);
    // A JSON object decodes to an associative array; [] and lists don't count.
    if (!is_array($report) || (count($report) > 0 && array_keys($report) === range(0, count($report) - 1))) {
      json_failure('bad-report', 'Report must be a JSON object.');
    } else {
      // A failure to store the details (logged) must not fail the heartbeat.
      write_recorder_report($report);
      write_raceinfo('replay_last_contact', time());
      if (isset($report['state']) && $report['state'] === 'trouble') {
        $trouble = isset($report['trouble']) && is_string($report['trouble']) ? $report['trouble'] : '';
        write_raceinfo('replay_state', REPLAY_TROUBLE);
        write_raceinfo('replay_trouble', $trouble === '' ? 'Recorder reports trouble' : substr($trouble, 0, 200));
      } else {
        write_raceinfo('replay_state', REPLAY_CONNECTED);
      }
      // When the recorder is running it is the sole source of replay status
      // (clip-mode replay displays don't report), so the status is always Ready.
      write_raceinfo('replay_reported', 0);

      $requested = intval(read_raceinfo('replay-preview-requested', 0));
      json_out('record_after_ms', intval(read_raceinfo('replay-record-after', 0)));
      json_out('skipback_ms', intval(read_raceinfo('replay-skipback', 4000)));
      json_out('preview_wanted', $requested + REPLAY_PREVIEW_WANTED_SECONDS >= time());
      json_success();
    }
  }
} else {
  json_not_authorized();
}
?>
