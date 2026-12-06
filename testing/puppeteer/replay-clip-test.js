// Tests replay.php clip mode.  Usage:
//   REPLAY_TEST_DB=/path/to/derbynet.sqlite3 node replay-clip-test.js http://host:port
// The server's database must have a (writable) RaceInfo table, a
// video-directory containing a.mp4, and _websocket_url set to a non-empty value
// (a fake MessagePoller is injected, so no websocket server is needed).
// Requires the sqlite3 command-line tool.
const assert = require('./assert.js');
const puppeteer = require('puppeteer');
const { execFileSync } = require('child_process');

var root = process.argv.length > 2 ? process.argv[2] : 'http://localhost/derbynet';
if (root.substring(0, 'http://'.length) != 'http://') {
  root = 'http://' + root;
}
root = root.replace(/\/$/, '');

const db = process.env.REPLAY_TEST_DB;
if (!db) {
  console.error('REPLAY_TEST_DB must name the sqlite database');
  process.exit(2);
}
function set_clip_mode(on) {
  execFileSync('sqlite3', [db, "DELETE FROM RaceInfo WHERE ItemKey='replay-clip-mode';" +
                           (on ? "INSERT INTO RaceInfo(ItemKey, ItemValue) VALUES('replay-clip-mode','1');" : "")]);
}

// Replaces message-poller.js with a fake that records instances and lets the
// test deliver messages.
const FAKE_POLLER = `
window.fake_pollers = [];
function make_id_string(stem) { return stem + 'test'; }
function MessagePoller(recipient, on_message, topics) {
  this.recipient = recipient; this.on_message = on_message; this.topics = topics;
  window.fake_pollers.push(this);
}
window.deliver = function(cmd) {
  window.fake_pollers.forEach(function(p) {
    if (p.topics.indexOf('replay-commands') >= 0) { p.on_message({topic: 'replay-commands', cmd: cmd}); }
  });
};`;

async function new_page(browser) {
  const page = await browser.newPage();
  await page.setViewport({width: 800, height: 450});
  await page.setRequestInterception(true);
  page.on('request', req => {
    if (req.url().indexOf('hang.mp4') >= 0) {
      // Never answered: simulates a stalled download.
    } else if (req.url().indexOf('js/message-poller.js') >= 0) {
      req.respond({status: 200, contentType: 'application/javascript', body: FAKE_POLLER});
    } else {
      req.continue();
    }
  });
  page.on('pageerror', e => console.log('PAGE ERROR:', e.message));
  await page.goto(root + '/replay.php');
  // Messages posted to the interior frame are recorded in window.interior_msgs.
  await page.evaluate(() => {
    var w = document.querySelector('#interior').contentWindow;
    w.interior_msgs = [];
    w.addEventListener('message', e => w.interior_msgs.push(e.data));
  });
  return page;
}
const interior_msgs = page => page.evaluate(() => document.querySelector('#interior').contentWindow.interior_msgs.slice());
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function wait_for(page, fn, what) {
  try {
    await page.waitForFunction(fn, {timeout: 5000});
  } catch (e) {
    throw new Error('Timed out waiting for ' + what);
  }
}
// Is the clip video present and visible?
const clip_visible = page => page.evaluate(() => {
  var v = document.querySelector('#clip-video');
  if (!v) return false;
  var r = v.getBoundingClientRect();
  return r.width > 0 && r.height > 0 && getComputedStyle(v).visibility != 'hidden';
});

puppeteer.launch({args: ['--no-sandbox'], executablePath: process.env.PUPPETEER_EXECUTABLE_PATH}).then(async browser => {
  try {
    const can_h264 = await (async () => {
      const p = await browser.newPage();
      const r = await p.evaluate(() => document.createElement('video').canPlayType('video/mp4; codecs="avc1.42E01E"'));
      await p.close();
      return r != '';
    })();
    console.log('H.264 playback supported: ' + can_h264);

    // ---- Clip mode ----
    set_clip_mode(true);
    let page = await new_page(browser);

    assert.equal('undefined', await page.evaluate(() => typeof CircularFrameBuffer));
    assert.equal('undefined', await page.evaluate(() => typeof RemoteCamera));
    assert.equal(1, await page.evaluate(() => window.fake_pollers.length));
    assert.equal('replay-commands', await page.evaluate(() => window.fake_pollers[0].topics[0]));
    assert.equal(false, await clip_visible(page));

    // Ignored commands
    await page.evaluate(() => { deliver('REPLAY 4000 2 50'); deliver('RACE_STARTS 4000 2 50'); deliver('START foo'); });
    await sleep(200);
    assert.equal(false, await clip_visible(page));
    assert.equal(0, (await interior_msgs(page)).length);

    // Stale clip (t is 60 s old) is ignored
    const now = Math.floor(Date.now() / 1000);
    await page.evaluate(t => deliver('PLAY_CLIP video.php/a.mp4?t=' + t + ' 2 25'), now - 60);
    await sleep(300);
    assert.equal(false, await clip_visible(page));
    assert.equal(0, (await interior_msgs(page)).length);

    // Fresh clip, 2 showings at 25%
    await page.evaluate(t => deliver('PLAY_CLIP video.php/a.mp4?t=' + t + ' 2 25'), now);
    await wait_for(page, () => document.querySelector('#clip-video') &&
                   document.querySelector('#clip-video').getBoundingClientRect().width > 0, 'video to appear');
    assert.equal(true, await clip_visible(page));
    assert.equal(0.25, await page.evaluate(() => document.querySelector('#clip-video').playbackRate));
    assert.equal(true, await page.evaluate(() => document.querySelector('#clip-video').muted));
    assert.equal(['replay-started'], await interior_msgs(page));

    // Drive the two 'ended' events deterministically.
    await page.evaluate(() => document.querySelector('#clip-video').dispatchEvent(new Event('ended')));
    await sleep(100);
    assert.equal(['replay-started'], await interior_msgs(page));
    assert.equal(true, await clip_visible(page));
    await page.evaluate(() => document.querySelector('#clip-video').dispatchEvent(new Event('ended')));
    await wait_for(page, () => document.querySelector('#interior').contentWindow.interior_msgs.length == 2, 'replay-ended');
    assert.equal(['replay-started', 'replay-ended'], await interior_msgs(page));
    assert.equal(false, await clip_visible(page));

    if (can_h264) {
      // Really plays twice, then ends by itself.
      await page.evaluate(t => deliver('PLAY_CLIP video.php/a.mp4?t=' + t + ' 2 100'), Math.floor(Date.now() / 1000));
      await wait_for(page, () => document.querySelector('#interior').contentWindow.interior_msgs.length == 4,
                     'real playback to finish');
      assert.equal(['replay-started', 'replay-ended', 'replay-started', 'replay-ended'], await interior_msgs(page));
      assert.equal(false, await clip_visible(page));
    }

    // A 404 hides the video and posts replay-ended
    await page.evaluate(() => document.querySelector('#interior').contentWindow.interior_msgs.length = 0);
    await page.evaluate(t => deliver('PLAY_CLIP video.php/nonesuch.mp4?t=' + t + ' 2 25'), Math.floor(Date.now() / 1000));
    await wait_for(page, () => document.querySelector('#interior').contentWindow.interior_msgs.length == 2, 'error handling');
    assert.equal(['replay-started', 'replay-ended'], await interior_msgs(page));
    assert.equal(false, await clip_visible(page));

    const reset_msgs = () => page.evaluate(() => document.querySelector('#interior').contentWindow.interior_msgs.length = 0);
    const server_now = () => page.evaluate(() => Math.floor((Date.now() + g_server_time_offset_ms) / 1000));

    // A clip that never loads is abandoned by the watchdog.
    await reset_msgs();
    await page.evaluate(() => { g_clip_initial_cap_ms = 500; });
    await page.evaluate(t => deliver('PLAY_CLIP video.php/hang.mp4?t=' + t + ' 2 25'), await server_now());
    await sleep(200);
    assert.equal(true, await clip_visible(page));
    await wait_for(page, () => document.querySelector('#interior').contentWindow.interior_msgs.length == 2, 'watchdog');
    assert.equal(['replay-started', 'replay-ended'], await interior_msgs(page));
    assert.equal(false, await clip_visible(page));

    // Stale check uses server time: the stick's clock is 60 s slow, so the
    // server's offset is +60 s and a clip stamped with server time is fresh.
    await reset_msgs();
    await page.evaluate(() => { g_server_time_offset_ms = 60000; g_clip_initial_cap_ms = 20000; });
    await page.evaluate(t => deliver('PLAY_CLIP video.php/a.mp4?t=' + t + ' 2 25'), await server_now());
    await wait_for(page, () => document.querySelector('#clip-video') &&
                   document.querySelector('#clip-video').getBoundingClientRect().width > 0, 'skewed-clock clip to appear');
    assert.equal(['replay-started'], await interior_msgs(page));
    await page.evaluate(() => { for (var i = 0; i < 2; ++i) document.querySelector('#clip-video').dispatchEvent(new Event('ended')); });
    await wait_for(page, () => document.querySelector('#interior').contentWindow.interior_msgs.length == 2, 'skewed-clock replay-ended');
    // ... and a clip 60 s old by server time is still stale.
    await reset_msgs();
    await page.evaluate(t => deliver('PLAY_CLIP video.php/a.mp4?t=' + t + ' 2 25'), (await server_now()) - 60);
    await sleep(300);
    assert.equal(false, await clip_visible(page));
    assert.equal(0, (await interior_msgs(page)).length);
    await page.evaluate(() => { g_server_time_offset_ms = 0; });

    // Only relative video.php/ urls are accepted.
    for (const bad of ['http://example.com/a.mp4', '/video.php/a.mp4', 'other.php/a.mp4', 'video.php/../a.mp4']) {
      await page.evaluate((u, t) => deliver('PLAY_CLIP ' + u + '?t=' + t + ' 2 25'), bad, now);
      await sleep(200);
      assert.equal(false, await clip_visible(page));
      assert.equal(0, (await interior_msgs(page)).length);
    }

    // No replay.message polling in clip mode
    let polled = false;
    page.on('request', req => { if (req.method() == 'POST' && (req.postData() || '').indexOf('replay.message') >= 0) polled = true; });
    await sleep(500);
    assert.equal(false, polled);
    await page.close();

    // ---- Legacy mode ----
    set_clip_mode(false);
    page = await new_page(browser);
    assert.equal('function', await page.evaluate(() => typeof CircularFrameBuffer));
    assert.equal('undefined', await page.evaluate(() => typeof window.play_clip));
    const made = await page.evaluate(() => {
      var c = document.createElement('canvas');
      c.width = 64; c.height = 64; c.getContext('2d').fillRect(0, 0, 10, 10);
      on_stream_ready(c.captureStream());
      return g_recorder instanceof CircularFrameBuffer;
    });
    assert.equal(true, made);
    await page.close();

    console.log('PASS');
    await browser.close();
  } catch (e) {
    console.log('FAIL:', e.message);
    await browser.close();
    process.exit(1);
  }
});
