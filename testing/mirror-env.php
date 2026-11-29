<?php
// auto_prepend_file for the test servers: php -S does not copy environment
// variables into $_SERVER, which DerbyNet reads for DERBYNET_CONFIG_DIR.
$dir = getenv('DERBYNET_CONFIG_DIR');
if ($dir !== false) {
  $_SERVER['DERBYNET_CONFIG_DIR'] = $dir;
}
