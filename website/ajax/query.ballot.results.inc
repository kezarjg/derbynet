<?php

// Live vote tallies, including racer names: only for those who judge awards.
if (have_permission(JUDGING_PERMISSION)) {
  require_once('inc/voterid.inc');
  json_out('awards', vote_tabulations());
} else {
  json_not_authorized();
}

?>
