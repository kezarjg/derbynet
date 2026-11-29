<?php
// The award list includes assigned winners and vote tallies, so it's limited
// to the roles whose pages use it: judging (judging.php), the awards editor
// (awards-editor.php) and printing (print.php).
if (have_permission(JUDGING_PERMISSION) ||
    have_permission(EDIT_AWARDS_PERMISSION) ||
    have_permission(ASSIGN_RACER_IMAGE_PERMISSION)) {
  require_once('inc/json-awards.inc');

  $adhoc = isset($_GET['adhoc']) ? $_GET['adhoc'] : 1;
  json_out_awards($adhoc);
} else {
  json_not_authorized();
}
?>
