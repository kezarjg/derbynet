<?php

// If _ws_trigger_port is configured, sends $raw_msg (an array) over the trigger
// port.  $raw_msg should include a 'url' field to identify the websocket server
// the message is for.
//
// _ws_trigger_port allows server-side access to the websocket-based message
// system, without having to set up a websocket.
//
// Never raises a fatal error: if the websocket server is down or hung, the
// failure is logged and false is returned, so that the request that wanted to
// send the message can carry on.  Connecting and writing are each limited to
// about a second.  Returns true only if the whole message was written.
function maybe_send_ws_trigger($raw_msg) {
  $websocket_port = read_raceinfo('_ws_trigger_port');
  if (!$websocket_port) {
    return false;
  }
  $msg = json_encode($raw_msg);
  if ($msg === false) {
    error_log("maybe_send_ws_trigger: json_encode failed: ".json_last_error_msg());
    return false;
  }
  $data = '@'.strval(strlen($msg))."\n".$msg;

  // _ws_trigger_port values is (port) : (ipaddr)
  $parts = explode(':', $websocket_port, 2);
  if (count($parts) != 2) {
    error_log("maybe_send_ws_trigger: bad _ws_trigger_port '$websocket_port'");
    return false;
  }
  $errno = 0;
  $errstr = '';
  $fp = @stream_socket_client('tcp://'.$parts[1].':'.intval($parts[0]), $errno, $errstr, 1.0);
  if ($fp === false) {
    error_log("maybe_send_ws_trigger: unable to connect to $websocket_port: $errstr ($errno)");
    return false;
  }
  stream_set_timeout($fp, 1);
  $deadline = microtime(true) + 1.5;
  $len = strlen($data);
  $written = 0;
  while ($written < $len) {
    $n = @fwrite($fp, substr($data, $written));
    if ($n === false || $n === 0 || microtime(true) > $deadline) {
      error_log("maybe_send_ws_trigger: write failed or timed out after $written of $len bytes");
      fclose($fp);
      return false;
    }
    $written += $n;
  }
  fclose($fp);
  return true;
}

?>
