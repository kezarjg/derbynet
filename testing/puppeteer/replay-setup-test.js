// Tests replay-setup.php (the replay recorder's camera setup page).  Usage:
//   node replay-setup-test.js http://host:port
// Logs in as the race coordinator, then fakes the recorder: GET
// query=replay.recorder returns a canned report and POSTs of
// replay.recorder-settings are recorded (and answered with success).
const assert = require('./assert.js');
const puppeteer = require('puppeteer');

var root = process.argv.length > 2 ? process.argv[2] : 'http://localhost/derbynet';
if (root.substring(0, 'http://'.length) != 'http://') {
  root = 'http://' + root;
}
root = root.replace(/\/$/, '');

const ELP = '/dev/v4l/by-id/usb-Global_Shutter_Camera_Global_Shutter_Camera_2605160001-video-index0';
const REPORT = {
  state: 'ok', trouble: '', fps: 119.8, free_bytes: 18e9, preview: true,
  cameras: [{id: ELP, name: 'Global_Shutter_Camera_Global_Shutter_Camera_2605160001', kind: 'usb'}],
  formats: [{format: 'MJPG', width: 1280, height: 720, fps: [120, 60, 30]},
            {format: 'MJPG', width: 640, height: 360, fps: [120]},
            {format: 'YUYV', width: 640, height: 480, fps: [30]}],
  controls: {exposure_time_absolute: {min: 1, max: 5000, value: 20},
             gain: {min: 0, max: 255, value: 128},
             white_balance_temperature: {min: 2800, max: 6500, value: 4600}},
  settings: {source: {kind: 'usb', device: ELP}, width: 1280, height: 720, fps: 120,
             exposure: 20, gain: 128, white_balance: 'auto', mains_hz: 60,
             buffer_seconds: 30, latency_ms: 0, encoder: 'vaapi'}
};
// 1x1 gray JPEG
const JPEG = Buffer.from('/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA=', 'base64');

const sleep = ms => new Promise(r => setTimeout(r, ms));
async function wait_for(page, fn, what, arg) {
  try {
    await page.waitForFunction(fn, {timeout: 5000}, arg);
  } catch (e) {
    throw new Error('Timed out waiting for ' + what);
  }
}

puppeteer.launch({args: ['--no-sandbox'], executablePath: process.env.PUPPETEER_EXECUTABLE_PATH}).then(async browser => {
  try {
    const page = await browser.newPage();
    await page.setViewport({width: 1200, height: 900});
    page.on('pageerror', e => console.log('PAGE ERROR:', e.message));

    await page.goto(root + '/login.php');
    await page.evaluate(() => window.handle_login('RaceCoordinator', 'doyourbest'));
    await page.waitForNavigation();

    var posts = [];
    var age = 1;
    var previews = 0;
    await page.setRequestInterception(true);
    page.on('request', req => {
      const url = req.url();
      const body = req.postData() || '';
      if (url.indexOf('query=replay.recorder') >= 0) {
        req.respond({status: 200, contentType: 'application/json',
                     body: JSON.stringify({outcome: {summary: 'success'}, report: REPORT, report_age: age})});
      } else if (req.method() == 'POST' && body.indexOf('replay.recorder-settings') >= 0) {
        posts.push(new URLSearchParams(body));
        req.respond({status: 200, contentType: 'application/json',
                     body: JSON.stringify({outcome: {summary: 'success'}})});
      } else if (url.indexOf('replay-preview.php') >= 0) {
        previews++;
        req.respond({status: 200, contentType: 'image/jpeg', body: JPEG});
      } else {
        req.continue();
      }
    });
    await page.goto(root + '/replay-setup.php');

    // The status line and the camera and mode lists come from the report.
    await wait_for(page, () => document.getElementById('status-fps').textContent.indexOf('119.8') >= 0, 'status');
    assert.equal('Recording', await page.$eval('#status-state', e => e.textContent));
    assert.equal(true, (await page.$eval('#status-disk', e => e.textContent)).indexOf('18.0 GB') >= 0);
    const cams = await page.$$eval('#camera option', os => os.map(o => [o.value, o.textContent]));
    assert.equal(2, cams.length);
    assert.equal(ELP, cams[0][0]);
    assert.equal(true, cams[0][1].indexOf('Global_Shutter_Camera') >= 0);
    assert.equal('RTSP...', cams[1][1]);
    assert.equal(ELP, await page.$eval('#camera', e => e.value));
    const modes = await page.$$eval('#mode option', os => os.map(o => o.textContent));
    assert.equal(['1280×720 @ 120 fps', '1280×720 @ 60 fps', '1280×720 @ 30 fps', '640×360 @ 120 fps'], modes);
    assert.equal('1280x720@120', await page.$eval('#mode', e => e.value));
    assert.equal('2.0', await page.$eval('#exposure-value', e => e.textContent));
    assert.equal(false, await page.$eval('#rtsp-url', e => e.offsetParent !== null));

    // The preview reloads about every 200 ms.
    const before = previews;
    await sleep(1100);
    assert.equal(true, previews - before >= 3);

    // Moving exposure posts the setting right away, unsaved, debounced.
    await page.$eval('#exposure', e => { e.value = 15; e.dispatchEvent(new Event('input', {bubbles: true})); });
    assert.equal('1.5', await page.$eval('#exposure-value', e => e.textContent));
    await sleep(100);
    assert.equal(0, posts.length);  // still debouncing
    await sleep(500);
    assert.equal(1, posts.length);
    assert.equal('{"exposure":15}', posts[0].get('settings'));
    assert.equal('0', posts[0].get('save'));

    // A burst of changes is one post.
    await page.$eval('#gain', e => { e.value = 100; e.dispatchEvent(new Event('input', {bubbles: true})); });
    await page.$eval('#gain', e => { e.value = 90; e.dispatchEvent(new Event('input', {bubbles: true})); });
    await page.select('#mains', '50');
    await sleep(600);
    assert.equal(2, posts.length);
    assert.equal({gain: 90, mains_hz: 50}, JSON.parse(posts[1].get('settings')));

    // Choosing a mode posts width, height and fps.
    await page.select('#mode', '640x360@120');
    await sleep(600);
    assert.equal(3, posts.length);
    assert.equal({width: 640, height: 360, fps: 120}, JSON.parse(posts[2].get('settings')));

    // Choosing RTSP shows its fields and no camera controls.
    await page.select('#camera', '@rtsp');
    await sleep(600);
    assert.equal(true, await page.$eval('#rtsp-url', e => e.offsetParent !== null));
    assert.equal(false, await page.$eval('#exposure', e => e.offsetParent !== null));
    assert.equal(3, posts.length);  // nothing posted without an address
    await sleep(2500);              // a report arriving doesn't undo the choice
    assert.equal('@rtsp', await page.$eval('#camera', e => e.value));
    await page.type('#rtsp-url', 'http://nope');
    await page.$eval('#rtsp-url', e => e.dispatchEvent(new Event('change', {bubbles: true})));
    await sleep(600);
    assert.equal(3, posts.length);  // not an rtsp:// address
    await page.$eval('#rtsp-url', e => { e.value = 'rtsp://cam/stream'; e.dispatchEvent(new Event('change', {bubbles: true})); });
    await sleep(600);
    assert.equal(4, posts.length);
    var rs = JSON.parse(posts[3].get('settings'));
    assert.equal('rtsp', rs.source.kind);
    assert.equal('rtsp://cam/stream', rs.source.url);

    // Save posts save=1; Test replay and Rescan post commands.
    await page.click('#save');
    await wait_for(page, () => document.getElementById('message').textContent == 'Saved', 'saved message');
    assert.equal(5, posts.length);
    assert.equal('1', posts[4].get('save'));
    await page.click('#test-replay');
    await sleep(300);
    assert.equal('test', posts[5].get('command'));
    await page.click('#rescan');
    await sleep(300);
    assert.equal('rescan', posts[6].get('command'));

    // A stale report is not shown as healthy.
    age = 30;
    await wait_for(page, () => document.getElementById('status-state').textContent.indexOf('not reporting') >= 0, 'stale report');
    assert.equal(true, (await page.$eval('#status-state', e => e.textContent)).indexOf('30 s ago') >= 0);
    assert.equal(true, await page.$eval('#replay-setup', e => e.classList.contains('trouble')));

    console.log('PASS');
    await browser.close();
  } catch (e) {
    console.log('FAIL:', e.message);
    await browser.close();
    process.exit(1);
  }
});
