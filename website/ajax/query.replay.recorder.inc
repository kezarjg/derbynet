<?php
// Returns the replay recorder's latest report (see action.replay.recorder-report)
// for the camera setup page: report (an object, or null if the recorder has
// never reported) and report_age (seconds since the replay last made contact).

require_once('inc/replay.inc');

if (have_permission(SET_UP_PERMISSION)) {
  $report = read_recorder_report();
  json_out('report', $report === null ? null : $report);
  $contact = intval(read_raceinfo('replay_last_contact', 0));
  json_out('report_age', $contact > 0 ? time() - $contact : null);
} else {
  json_not_authorized();
}
?>
