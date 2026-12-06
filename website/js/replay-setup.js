'use strict';

// Camera setup page for the replay recorder add-on.  Shows the recorder's
// latest report (polled every 2 s), the live preview (the recorder writes
// preview.jpg while this page asks for it, through replay-preview.php), and
// controls that post replay.recorder-settings.  Changes apply live (save=0,
// debounced); Save asks the recorder to write them to its settings file.

var DEBOUNCE_MS = 300;
var PREVIEW_MS = 200;
var POLL_MS = 2000;
var HOLD_MS = 3000;  // after an edit, don't let a report overwrite the controls
var RTSP = '@rtsp';
var TEST = '@test';
var WB_STEPS = [2800, 3500, 4500, 5500, 6500];

var STALE_S = 6;           // three missed 2 s reports
var g_rtsp_draft = false;  // RTSP chosen, but no address typed yet: nothing posted
var g_report = null;       // latest report from the recorder
var g_pending = {};        // changes not yet posted
var g_debounce = null;
var g_last_edit = 0;
var g_preview_loading = false;
var g_preview_n = 0;

function $id(id) { return document.getElementById(id); }

function post_settings(save) {
  var settings = JSON.stringify(g_pending);
  g_pending = {};
  clearTimeout(g_debounce);
  g_debounce = null;
  show_message(save ? 'Saving...' : '');
  $.ajax('action.php', {
    type: 'POST',
    data: {action: 'replay.recorder-settings', settings: settings, save: save ? 1 : 0},
    success: function(data) {
      if (data && data.outcome && data.outcome.summary == 'success') {
        show_message(save ? 'Saved' : '');
      } else {
        show_message((data && data.outcome && data.outcome.description) || 'The change was refused');
      }
    },
    error: function() { show_message('Could not reach DerbyNet'); }
  });
}

function post_command(command) {
  $.ajax('action.php', {
    type: 'POST',
    data: {action: 'replay.recorder-settings', command: command},
    success: function(data) {
      if (data && data.outcome && data.outcome.summary == 'success') {
        show_message(command == 'test' ? 'Test replay sent' : 'Rescanning');
      } else {
        show_message((data && data.outcome && data.outcome.description) || 'Failed');
      }
    },
    error: function() { show_message('Could not reach DerbyNet'); }
  });
}

function show_message(text) { $id('message').textContent = text; }

// Records a change and posts it, debounced.
function change(key, value) {
  if (key == 'source') {
    g_pending.source = value;
  } else {
    g_pending[key] = value;
  }
  g_last_edit = Date.now();
  clearTimeout(g_debounce);
  g_debounce = setTimeout(function() { post_settings(false); }, DEBOUNCE_MS);
}

function current_source() {
  return (g_report && g_report.settings && g_report.settings.source) || {kind: 'usb'};
}

// ----------------------------------------------------------- rendering ---

function set_options(select, options, selected) {
  var sig = JSON.stringify(options);
  if (select.getAttribute('data-sig') != sig) {
    select.setAttribute('data-sig', sig);
    select.innerHTML = '';
    options.forEach(function(o) {
      var opt = document.createElement('option');
      opt.value = o.value;
      opt.textContent = o.label;
      select.appendChild(opt);
    });
  }
  select.value = selected;
}

function camera_options(report) {
  var opts = (report.cameras || []).filter(function(c) { return c.kind == 'usb'; })
      .map(function(c) { return {value: c.id, label: c.name + ' (USB)'}; });
  opts.push({value: RTSP, label: 'RTSP...'});
  var src = (report.settings || {}).source || {};
  if (src.kind == 'test') {
    opts.push({value: TEST, label: 'Test pattern'});
  } else if (src.kind != 'rtsp' && !opts.some(function(o) { return o.value == src.device; })) {
    opts.unshift({value: src.device || '', label: (src.device || 'no camera') + ' (not found)'});
  }
  return opts;
}

function camera_value(src) {
  return src.kind == 'rtsp' ? RTSP : src.kind == 'test' ? TEST : (src.device || '');
}

function mode_value(w, h, fps) { return w + 'x' + h + '@' + fps; }

function mode_options(report) {
  var formats = report.formats || [];
  var mjpg = formats.filter(function(f) { return f.format == 'MJPG'; });
  var seen = {};
  var opts = [];
  (mjpg.length ? mjpg : formats).forEach(function(f) {
    (f.fps || []).forEach(function(r) {
      var v = mode_value(f.width, f.height, r);
      if (!seen[v]) {
        seen[v] = true;
        opts.push({value: v, label: f.width + '×' + f.height + ' @ ' + r + ' fps'});
      }
    });
  });
  var s = report.settings || {};
  var cur = mode_value(s.width, s.height, s.fps);
  if (!seen[cur]) {
    opts.push({value: cur, label: s.width + '×' + s.height + ' @ ' + s.fps + ' fps'});
  }
  return opts;
}

function render_not_reporting(age) {
  var root = $id('replay-setup');
  root.classList.remove('ok');
  root.classList.add('trouble');
  $id('status-state').textContent = 'Recorder not reporting' +
      (age == null ? '' : ' (last report ' + age + ' s ago)');
  $id('status-fps').textContent = '';
  $id('status-disk').textContent = '';
  $id('status-trouble').textContent = '';
}

function render_status(report) {
  var root = $id('replay-setup');
  var ok = report.state == 'ok';
  root.classList.toggle('ok', ok);
  root.classList.toggle('trouble', !ok);
  $id('status-state').textContent = ok ? 'Recording' : 'Trouble';
  $id('status-fps').textContent = report.fps == null ? '' : report.fps.toFixed(1) + ' fps';
  $id('status-disk').textContent = report.free_bytes == null ? ''
      : 'disk ' + (report.free_bytes / 1e9).toFixed(1) + ' GB free';
  $id('status-trouble').textContent = report.trouble || '';
}

function render_controls(report) {
  var s = report.settings || {};
  var src = s.source || {kind: 'usb'};
  var root = $id('replay-setup');
  if (src.kind == 'rtsp') {
    g_rtsp_draft = false;
  }
  root.classList.toggle('rtsp', src.kind == 'rtsp' || g_rtsp_draft);

  set_options($id('camera'), camera_options(report), g_rtsp_draft ? RTSP : camera_value(src));
  if (!g_rtsp_draft) {
    $id('rtsp-url').value = src.url || '';
    $id('rtsp-transport').value = src.transport || 'tcp';
    $id('rtsp-latency').value = s.latency_ms || 0;
  }

  set_options($id('mode'), mode_options(report), mode_value(s.width, s.height, s.fps));

  var ctl = report.controls || {};
  var ex = ctl.exposure_time_absolute || {};
  var exp = $id('exposure');
  exp.min = ex.min || 1;
  exp.max = Math.min(ex.max || 83, 83);
  exp.value = s.exposure;
  $id('exposure-value').textContent = (exp.value / 10).toFixed(1);
  var gn = ctl.gain || {};
  var gain = $id('gain');
  gain.min = gn.min == null ? 0 : gn.min;
  gain.max = gn.max == null ? 255 : gn.max;
  gain.value = s.gain;
  $id('gain-value').textContent = gain.value;

  var wb = ctl.white_balance_temperature || {};
  var wbs = [{value: 'auto', label: 'auto'}];
  WB_STEPS.forEach(function(k) {
    if ((wb.min == null || k >= wb.min) && (wb.max == null || k <= wb.max)) {
      wbs.push({value: String(k), label: k + ' K'});
    }
  });
  if (s.white_balance != 'auto' && !wbs.some(function(o) { return o.value == String(s.white_balance); })) {
    wbs.push({value: String(s.white_balance), label: s.white_balance + ' K'});
  }
  set_options($id('white-balance'), wbs, String(s.white_balance));
  $id('mains').value = String(s.mains_hz);
}

function render(report, age) {
  g_report = report;
  if (age != null && age > STALE_S) {
    render_not_reporting(age);
  } else {
    render_status(report);
  }
  var editing = Object.keys(g_pending).length > 0 || Date.now() - g_last_edit < HOLD_MS;
  if (!editing) {
    render_controls(report);
  }
}

function poll() {
  $.ajax('action.php', {
    type: 'GET',
    data: {query: 'replay.recorder'},
    success: function(data) {
      if (data && data.report) {
        render(data.report, data.report_age);
      } else {
        render_not_reporting(null);
      }
    },
    complete: function() { setTimeout(poll, POLL_MS); }
  });
}

// ------------------------------------------------------------- preview ---

function reload_preview() {
  if (document.hidden || g_preview_loading) {
    return;
  }
  g_preview_loading = true;
  g_preview_n += 1;
  $id('preview').src = 'replay-preview.php?' + g_preview_n;
}

// ------------------------------------------------------------- wiring ---

function on_camera_change() {
  var v = $id('camera').value;
  g_rtsp_draft = (v == RTSP);
  if (v == RTSP) {
    // Show the fields, but post nothing until there is an address: an rtsp
    // source without one would take the recorder down.
    $id('replay-setup').classList.add('rtsp');
    on_rtsp_change();
  } else if (v == TEST) {
    change('source', {kind: 'test'});
  } else {
    change('source', {kind: 'usb', device: v});
    if (g_report && g_report.settings && g_report.settings.encoder == 'copy') {
      change('encoder', 'vaapi');
    }
    $id('replay-setup').classList.remove('rtsp');
  }
}

function on_rtsp_change() {
  var url = $id('rtsp-url').value.trim();
  if (url.indexOf('rtsp://') != 0 || url.length <= 'rtsp://'.length) {
    show_message(url == '' ? '' : 'The address must start with rtsp://');
    return;
  }
  change('source', {kind: 'rtsp', url: url,
                    transport: $id('rtsp-transport').value});
  change('latency_ms', parseInt($id('rtsp-latency').value, 10) || 0);
}

$(function() {
  $id('camera').addEventListener('change', on_camera_change);
  $id('rtsp-url').addEventListener('change', on_rtsp_change);
  $id('rtsp-transport').addEventListener('change', on_rtsp_change);
  $id('rtsp-latency').addEventListener('change', on_rtsp_change);
  $id('mode').addEventListener('change', function() {
    var m = /^(\d+)x(\d+)@([\d.]+)$/.exec($id('mode').value);
    if (m) {
      change('width', parseInt(m[1], 10));
      change('height', parseInt(m[2], 10));
      change('fps', Math.round(parseFloat(m[3])));
    }
  });
  $id('exposure').addEventListener('input', function() {
    var v = parseInt($id('exposure').value, 10);
    $id('exposure-value').textContent = (v / 10).toFixed(1);
    change('exposure', v);
  });
  $id('gain').addEventListener('input', function() {
    var v = parseInt($id('gain').value, 10);
    $id('gain-value').textContent = v;
    change('gain', v);
  });
  $id('white-balance').addEventListener('change', function() {
    var v = $id('white-balance').value;
    change('white_balance', v == 'auto' ? 'auto' : parseInt(v, 10));
  });
  $id('mains').addEventListener('change', function() {
    change('mains_hz', parseInt($id('mains').value, 10));
  });
  $id('rescan').addEventListener('click', function() { post_command('rescan'); });
  $id('test-replay').addEventListener('click', function() { post_command('test'); });
  $id('save').addEventListener('click', function() { post_settings(true); });

  var img = $id('preview');
  img.addEventListener('load', function() { g_preview_loading = false; });
  img.addEventListener('error', function() { g_preview_loading = false; });
  setInterval(reload_preview, PREVIEW_MS);
  reload_preview();
  poll();
});
