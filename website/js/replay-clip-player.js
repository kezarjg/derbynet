'use strict';

// Clip-mode player for replay.php.  In clip mode the replay recorder add-on
// records the finish line; each PLAY_CLIP command names an MP4 to play:
//
//   PLAY_CLIP <url> <showings> <rate>
//
// where url is relative to the site root and ends with ?t=<unix time>, and rate
// is a percentage (25 means quarter speed).
//
// Depends on announce_to_interior() from replay.php, which posts
// 'replay-started' and 'replay-ended' to the interior kiosk page.
//
// A clip whose t= is more than this many seconds older than the page's clock is
// stale and is ignored.
var g_clip_max_age_s = 30;

// Offset (ms) to add to Date.now() to get the server's clock; replay.php sets
// it at page load.  Stale-clip checks use server time, because the stick's own
// clock may be wrong (NTP is often blocked).
var g_server_time_offset_ms = 0;

// Watchdog: if a clip hasn't finished within this many ms of starting, give up
// so the kiosk page is never left covered.  Once the duration is known, the cap
// becomes duration / rate * showings plus the margin.
var g_clip_initial_cap_ms = 20000;
var g_clip_cap_margin_ms = 5000;

// Only relative video.php/ urls are played.
var g_clip_url_pattern = /^video\.php\/[^?#]+\?t=\d+$/;

// State of the clip being played, or null.
var g_clip = null;

// Resets everything, hiding the video.  Does not announce anything.
function clip_teardown() {
  var clip = g_clip;
  g_clip = null;
  if (clip) {
    clearTimeout(clip.watchdog);
    var video = clip.video;
    video.removeAttribute('src');
    video.load();
    video.remove();
  }
  document.getElementById('clip-background').classList.add('hidden');
}

function clip_finish() {
  if (g_clip == null) {
    return;
  }
  clip_teardown();
  announce_to_interior('replay-ended');
}

// Returns the unix time from the t= query parameter of a clip url, or NaN.
function clip_url_time(url) {
  var m = /[?&]t=(\d+)/.exec(url);
  return m ? parseInt(m[1]) : NaN;
}

function play_clip(cmdline) {
  var fields = cmdline.trim().split(/\s+/);
  var url = fields[1];
  var showings = parseInt(fields[2]);
  var rate = parseInt(fields[3]);
  if (!url || !g_clip_url_pattern.test(url) || url.indexOf('..') >= 0 || isNaN(showings) || showings < 1) {
    console.log('Malformed PLAY_CLIP ignored: ' + cmdline);
    return;
  }
  if (isNaN(rate) || rate <= 0) {
    rate = 100;
  }

  var t = clip_url_time(url);
  if (!isNaN(t) && t * 1000 < Date.now() + g_server_time_offset_ms - g_clip_max_age_s * 1000) {
    console.log('Stale PLAY_CLIP ignored: ' + cmdline);
    return;
  }

  // A new clip replaces any clip still in progress.
  if (g_clip != null) {
    clip_teardown();
  }

  var video = document.createElement('video');
  video.id = 'clip-video';
  video.className = 'full-window';
  video.muted = true;
  video.setAttribute('muted', 'muted');
  video.setAttribute('playsinline', 'playsinline');
  video.preload = 'auto';
  // Setting src resets playbackRate to defaultPlaybackRate, so set both.
  video.defaultPlaybackRate = rate / 100;
  video.playbackRate = rate / 100;

  var clip = {video: video, remaining: showings};
  g_clip = clip;

  var arm_watchdog = function(ms) {
    clearTimeout(clip.watchdog);
    clip.watchdog = setTimeout(function() {
      if (g_clip === clip) {
        console.log('Clip watchdog expired: ' + url);
        clip_finish();
      }
    }, ms);
  };
  arm_watchdog(g_clip_initial_cap_ms);

  video.addEventListener('loadedmetadata', function() {
    if (g_clip !== clip) {
      return;
    }
    video.playbackRate = rate / 100;
    if (isFinite(video.duration) && video.duration > 0) {
      arm_watchdog(video.duration * 1000 / (rate / 100) * showings + g_clip_cap_margin_ms);
    }
  });
  video.addEventListener('ended', function() {
    if (g_clip !== clip) {
      return;
    }
    if (--clip.remaining > 0) {
      video.currentTime = 0;
      video.play().catch(function() { if (g_clip === clip) { clip_finish(); } });
    } else {
      clip_finish();
    }
  });
  video.addEventListener('error', function() {
    if (g_clip === clip) {
      console.log('Clip failed to load or decode: ' + url);
      clip_finish();
    }
  });

  document.getElementById('clip-background').appendChild(video);
  document.getElementById('clip-background').classList.remove('hidden');
  announce_to_interior('replay-started');
  video.src = url;
  video.play().catch(function(e) {
    if (g_clip === clip) {
      console.log('Clip play() failed: ' + e);
      clip_finish();
    }
  });
}
