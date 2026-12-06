<?php
// Serves the replay recorder's live camera preview image.  Deliberately does
// not start a session (so it never holds the session lock) and needs no role:
// it only reads one image.  Requesting it tells the recorder, through the next
// report response, that a preview is wanted.

$preview = '/dev/shm/derbynet-replay/preview.jpg';
$max_age = 5;

require_once('inc/data.inc');
try {
  write_raceinfo('replay-preview-requested', time());
} catch (Exception $e) {
  error_log('replay-preview.php: '.$e->getMessage());
}

header('Content-Type: image/jpeg');
header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
header('Pragma: no-cache');

$mtime = @filemtime($preview);
$data = ($mtime !== false && time() - $mtime <= $max_age) ? @file_get_contents($preview) : false;
if ($data === false || $data === '') {
  // 1x1 gray JPEG
  $data = base64_decode('/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA=');
}
header('Content-Length: '.strlen($data));
echo $data;
?>
