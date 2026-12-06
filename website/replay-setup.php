<?php @session_start();
require_once('inc/data.inc');
require_once('inc/authorize.inc');
session_write_close();
require_once('inc/banner.inc');
require_once('inc/replay.inc');

require_permission(SET_UP_PERMISSION);
?><!DOCTYPE html>
<html>
<head>
<meta http-equiv="Content-Type" content="text/html; charset=UTF-8"/>
<title>Replay Camera Setup</title>
<?php require('inc/stylesheet.inc'); ?>
<link rel="stylesheet" type="text/css" href="css/mobile.css"/>
<link rel="stylesheet" type="text/css" href="css/replay-setup.css"/>
<script type="text/javascript" src="js/jquery.js"></script>
<script type="text/javascript" src="js/ajax-setup.js"></script>
<script type="text/javascript" src="js/replay-setup.js?v=<?php echo time(); ?>"></script>
</head>
<body>
<?php make_banner('Replay Camera Setup', 'setup.php'); ?>

<div id="replay-setup">
  <div id="status-line"><span id="status-dot">&#9679;</span>
    <span id="status-state">Waiting for the recorder</span>
    <span id="status-fps"></span> <span id="status-disk"></span>
    <span id="status-trouble"></span></div>

  <div id="setup-columns">
    <div id="preview-box"><img id="preview" alt="Live camera preview"/></div>

    <div id="setup-controls">
      <div class="row"><label for="camera">Camera</label>
        <select id="camera"></select>
        <input type="button" id="rescan" value="Rescan"/></div>

      <div class="row rtsp-only"><label for="rtsp-url">Address</label>
        <input type="text" id="rtsp-url" placeholder="rtsp://user:password@host/stream"/></div>
      <div class="row rtsp-only"><label for="rtsp-transport">Transport</label>
        <select id="rtsp-transport"><option value="tcp">TCP</option><option value="udp">UDP</option></select>
        <label for="rtsp-latency" class="inline">Latency</label>
        <input type="number" id="rtsp-latency" min="0" max="5000" step="10" value="0"/> ms</div>

      <div class="row usb-only"><label for="mode">Mode</label>
        <select id="mode"></select></div>

      <div class="row usb-only"><label for="exposure">Exposure</label>
        <input type="range" id="exposure" min="1" max="83" value="20"/>
        <span id="exposure-value"></span> ms</div>
      <div class="row usb-only"><label for="gain">Gain</label>
        <input type="range" id="gain" min="0" max="255" value="128"/>
        <span id="gain-value"></span></div>
      <div class="row usb-only"><label for="white-balance">White balance</label>
        <select id="white-balance"><option value="auto">auto</option></select>
        <label for="mains" class="inline">Mains</label>
        <select id="mains"><option value="60">60 Hz</option><option value="50">50 Hz</option></select></div>
      <div class="row rtsp-only">Exposure, gain and white balance are set in the camera's own web page.</div>

      <div class="row buttons">
        <input type="button" id="test-replay" value="Test replay"/>
        <input type="button" id="save" value="Save"/>
        <span id="message"></span></div>
    </div>
  </div>
</div>
</body>
</html>
