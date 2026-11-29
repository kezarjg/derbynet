<?php
// Mirror mode only: delete every Voters and Votes row.  Requires the
// X-Derby-Mirror-Token header.

require_once('inc/mirror.inc');

if (!mirror_token_ok()) {
  json_not_authorized();
} else {
  $db->beginTransaction();
  $db->exec('DELETE FROM Votes');
  $db->exec('DELETE FROM Voters');
  $db->commit();
  json_success();
}
