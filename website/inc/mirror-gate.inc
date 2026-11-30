<?php
// On a mirror, only the pages parents use are served (see mirror_gate_page in
// inc/mirror.inc).  Required by inc/data.inc and inc/authorize.inc, so every
// page that touches the database or the session's permissions is covered, and
// directly by the few pages that load neither.
require_once('inc/mirror.inc');
mirror_gate_page();
?>
