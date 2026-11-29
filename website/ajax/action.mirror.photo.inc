<?php
// Mirror mode only: store one photo sent by the venue's sync agent.
//
// Multipart POST: kind = racers|cars, relpath = path relative to that kind's
// photo directory (render subdirectories allowed, e.g. 0-cropped/x.jpg), and
// the file itself in 'file'.
//
// Requires the X-Derby-Mirror-Token header.  The mirror's photo directories are
// the RaceInfo photo-directory / car-photo-directory (set by mirror.put).

require_once('inc/mirror.inc');

// True if $relpath is a plain relative path with no empty, '.' or '..'
// components, no component starting with a dot, no NUL or backslash, and an
// image extension (so nothing executable or a .htaccess can be planted).
function mirror_relpath_ok($relpath) {
  if ($relpath === '' || strpos($relpath, "\0") !== false || strpos($relpath, '\\') !== false
      || $relpath[0] == '/') {
    return false;
  }
  foreach (explode('/', $relpath) as $part) {
    if ($part === '' || $part[0] == '.') {
      return false;
    }
  }
  return in_array(strtolower(pathinfo($relpath, PATHINFO_EXTENSION)),
                  array('jpg', 'jpeg', 'png', 'gif', 'webp'), true);
}

// Create $dir (and parents) if needed; returns whether it's a directory.
function mirror_make_dirs($dir) {
  if (is_dir($dir)) {
    return true;
  }
  $old_mask = umask(0);
  $ok = @mkdir($dir, 0777, true);
  umask($old_mask);
  return $ok || is_dir($dir);
}

if (!mirror_token_ok()) {
  json_not_authorized();
} else {
  $kind = isset($_POST['kind']) ? $_POST['kind'] : '';
  $relpath = isset($_POST['relpath']) ? $_POST['relpath'] : '';
  $base = '';
  if ($kind == 'racers') {
    $base = (string) read_raceinfo('photo-directory');
  } else if ($kind == 'cars') {
    $base = (string) read_raceinfo('car-photo-directory');
  }

  if ($base === '') {
    json_failure('badkind', 'kind must be racers or cars, and the mirror must have that directory.');
  } else if (!is_string($relpath) || !mirror_relpath_ok($relpath)) {
    json_failure('badpath', 'relpath must be a relative path of an image file (jpg, jpeg, png, gif, webp) without dot-leading parts.');
  } else if (!isset($_FILES['file']) || !is_uploaded_file($_FILES['file']['tmp_name'])
             || $_FILES['file']['error'] != UPLOAD_ERR_OK) {
    json_failure('nofile', 'No file was uploaded.');
  } else {
    $target = rtrim($base, '/\\').'/'.$relpath;
    $tmp = $target.'.part'.getmypid();
    if (!mirror_make_dirs(dirname($target))) {
      json_failure('mkdir', 'Cannot create the photo directory.');
    } else if (!move_uploaded_file($_FILES['file']['tmp_name'], $tmp)) {
      json_failure('write', 'Cannot write the photo.');
    } else if (!rename($tmp, $target)) {
      @unlink($tmp);
      json_failure('write', 'Cannot write the photo.');
    } else {
      @chmod($target, 0666);
      json_success();
    }
  }
}
?>
