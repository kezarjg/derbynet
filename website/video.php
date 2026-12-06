<?php
// Serves replay clips (.mp4) from the video-directory:
//   video.php/<file>.mp4
// Supports a single byte range, as <video> elements require for seeking.
// No login is needed; the replay displays are unauthenticated.

require_once('inc/data.inc');
require_once('inc/path-info.inc');
require_once('inc/replay.inc');

function video_not_found() {
  http_response_code(404);
  header('Content-Type: text/plain');
  echo "Not found\n";
  exit(0);
}

$path = path_info();
if (isset($_SERVER['PATH_INFO'])) {
  $name = $path;
} else {
  // Derived from REQUEST_URI: still percent-encoded and may carry a query.
  $q = strpos($path, '?');
  $name = rawurldecode($q === false ? $path : substr($path, 0, $q));
}
if (strlen($name) < 2 || $name[0] != '/') {
  video_not_found();
}
$real = replay_clip_path(substr($name, 1));
if ($real === false) {
  video_not_found();
}
$size = filesize($real);
$fp = fopen($real, 'rb');
if ($size === false || $fp === false) {
  video_not_found();
}

$start = 0;
$end = $size - 1;
$partial = false;

// Only a single "bytes=a-b" range is honored.  Anything else that isn't
// well-formed (other units, multiple ranges, garbage) is ignored and the whole
// file is sent.  A well-formed range that can't be satisfied gets a 416.
$range = isset($_SERVER['HTTP_RANGE']) ? trim($_SERVER['HTTP_RANGE']) : '';
if ($range !== '' && preg_match('/^bytes=(\d*)-(\d*)$/', $range, $m) &&
    ($m[1] !== '' || $m[2] !== '')) {
  if ($m[1] === '') {
    // Suffix range: the last N bytes
    $n = intval($m[2]);
    if ($n == 0 || $size == 0) {
      $start = $size;  // unsatisfiable
    } else {
      $start = max(0, $size - $n);
    }
  } else {
    $start = intval($m[1]);
    if ($m[2] !== '') {
      $end = min($end, intval($m[2]));
      if (intval($m[2]) < $start) {
        $start = $size;  // inverted: treat as unsatisfiable
      }
    }
  }
  if ($start >= $size) {
    http_response_code(416);
    header('Content-Range: bytes */'.$size);
    header('Accept-Ranges: bytes');
    exit(0);
  }
  $partial = true;
}

header('Content-Type: video/mp4');
header('Accept-Ranges: bytes');
header('Cache-Control: no-cache');
if ($partial) {
  http_response_code(206);
  header("Content-Range: bytes $start-$end/$size");
}
$length = $size == 0 ? 0 : $end - $start + 1;
header('Content-Length: '.$length);

while (ob_get_level() > 0) {
  ob_end_clean();
}
if ($start > 0) {
  fseek($fp, $start);
}
$remaining = $length;
while ($remaining > 0 && !feof($fp) && !connection_aborted()) {
  $chunk = fread($fp, min(65536, $remaining));
  if ($chunk === false || $chunk === '') {
    break;
  }
  echo $chunk;
  flush();
  $remaining -= strlen($chunk);
}
fclose($fp);
