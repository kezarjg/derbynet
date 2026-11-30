<?php
require_once('inc/mirror-gate.inc');
require_once('inc/permissions.inc');
require_once('inc/roles.inc');
require_once('inc/mirror.inc');

if (!isset($_SESSION['role'])) {
  $_SESSION['role'] = '';
}

if (!isset($_SESSION['permissions'])) {
  $_SESSION['permissions'] = $roles['']['permissions'];
}

if (isset($_SESSION['setting_up'])) {
  $_SESSION['permissions'] |= SET_UP_PERMISSION;
}

// On a mirror, every request gets the same fixed permissions.  (Pages that load
// the database after this file get the release switch applied by a second call.)
if (mirror_mode()) {
  mirror_force_permissions();
}

// This only works where a header can appear...
function require_permission($perm) {
  if (($_SESSION['permissions'] & $perm) == 0) {
    header('Location: login.php');
    exit(0);
  }
}

function have_permission($perm) {
  return ($_SESSION['permissions'] & $perm) != 0;
}
?>
