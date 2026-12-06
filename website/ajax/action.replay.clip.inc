<?php
// $_POST['file'] - basename of a .mp4 in the video-directory
// $_POST['heat'] - video name from the START command (informational)
// $_POST['fps'], $_POST['duration_ms'] - informational
//
// Called by the replay recorder add-on when it has cut a clip.  Tells the
// replay displays to play it.

require_once('inc/replay.inc');

if (have_permission(TIMER_MESSAGE_PERMISSION)) {
  $file = isset($_POST['file']) ? $_POST['file'] : '';
  if (replay_clip_path($file) === false) {
    json_failure('no-such-clip', 'No such clip in the video directory.');
  } else {
    // 'sent' is false if no replay was there to receive the command.
    json_out('sent', send_replay_PLAY_CLIP($file, $url) ? true : false);
    json_out('url', $url);
    json_success();
  }
} else {
  json_not_authorized();
}
