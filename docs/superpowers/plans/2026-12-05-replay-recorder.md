# Replay Recorder Add-on Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** a 120 fps USB camera at the finish line feeds a recorder service on
the venue PC. After each heat, every replay display plays a slow-motion clip
within about 1–2 s, and the camera is set up from a web page with a live
preview. Race day is 2027-01-30.

**Architecture:**
- **The recorder** is a Python service in `extras/replay-recorder/`. It runs
  one long-lived ffmpeg process (V4L2 MJPEG → VAAPI decode → `scale_vaapi` →
  `h264_vaapi`) into 1 s MPEG-TS segments on tmpfs, and cuts clips by stream
  copy.
- **Commands:** it hears replay commands on the bundled WebSocket server, logs
  in to DerbyNet as the Timer role to report status and announce clips, and
  receives settings only through PHP via the trigger port.
- **DerbyNet's PHP** gains:
  - a clip announcement that sends `PLAY_CLIP`
  - a clip file server
  - a recorder report/settings channel
  - a camera setup page
  - clip mode in `replay.php`
- **Packaging:** the add-on is a separate `derbynet-replay` .deb, built by
  `installer/debian/build.xml` and installed on the venue PC by `derby-update`.

**Tech Stack:**
- **Recorder:** Python 3.13 (stdlib, plus `python3-websockets` 15), ffmpeg 7
  with VAAPI (i965, Bay Trail), `v4l2-ctl`.
- **WebSocket server:** Node 20 with `node-ws` (`extras/websocket/ws-server.js`).
- **DerbyNet:** PHP 8 on nginx + php-fpm.
- **Tests:** pytest for the recorder, `node --test` for the WebSocket server,
  bash tests in `testing/` (DerbyNet's style, PHP built-in server), puppeteer
  page tests in `testing/puppeteer/`, and bats for `extras/venue`.

**Spec:** `docs/superpowers/specs/2026-11-27-replay-recorder-design.md` (v3,
approved 2026-12-05, on `feature/venue-mirror`). Read it alongside this plan.

## Global Constraints

- **Branch:** `feature/replay-recorder` from `origin/master`. Open the PR into
  `venue`, the release branch the venue workflow builds, as
  `feature/mirror` was (PR #8).
- **Base work:** `origin/replay-dynamic-skipback`, rebased onto the branch in
  Task 2. Its RaceInfo keys `replay-skipback` (0 = "entire race"),
  `replay-num-showings`, `replay-rate` and `replay-record-after` (ms) are the
  replay settings. The recorder takes its post-trigger wait from
  `replay-record-after`.
- **Web server:** **nginx** + php-fpm, not Apache. The spec's "Apache snippet"
  is replaced by an nginx include: `/etc/nginx/derbynet/replay-websocket.snippet`,
  included in `sites-available/default` next to `derbynet/location.snippet`
  the same way `installer/debian/server/postinst` adds its include. Fix that
  line in the spec in Task 10.
- **Camera mode:**
  - 1280×720 MJPEG at 120 fps.
  - Device path:
    `/dev/v4l/by-id/usb-Global_Shutter_Camera_Global_Shutter_Camera_2605160001-video-index0`.
    Never hard-code `/dev/video0`.
  - At every camera open, set `power_line_frequency=2` (60 Hz), plus manual
    exposure (`auto_exposure=1`, `exposure_time_absolute` in 100 µs units,
    never above 83).
- **Encoder chain, exactly:**
  `-hwaccel vaapi -hwaccel_output_format vaapi -f v4l2 -input_format mjpeg -video_size 1280x720 -framerate 120 -i <dev> -vf scale_vaapi=format=nv12 -c:v h264_vaapi -profile:v main -b:v 12M -g 30 -bf 1`
  - `-bf 1` is required: it makes every other frame droppable, which the 60 fps
    copy depends on.
  - Without `scale_vaapi=format=nv12` the encoder fails ("No usable encoding
    profile found"), because the camera's JPEGs are 4:2:2.
- **Buffer:**
  - 1 s MPEG-TS segments in a tmpfs directory, default
    `/dev/shm/derbynet-replay/segments`.
  - Keep `buffer_seconds` worth (default 30).
  - The start time of each segment is recorded on the recorder's monotonic
    clock when the segment file appears.
- **Cut window:** if `RACE_STARTS` arrived for the current heat, cut from that
  time minus a 500 ms pre-roll. Otherwise cut from the `REPLAY` receipt time
  minus its skipback. The end is the `REPLAY` receipt time plus
  `replay-record-after`. Cap the length at `buffer_seconds`.
- **Clip output:** a normal-speed MP4 with `-c copy -movflags +faststart`, in
  the event's `video-directory`, named `<heat name>_<YYYYmmdd-HHMMSS>.mp4`
  (heat name from `START`, else `heat`).
- **60 fps copy:** next to each clip, `<same name>_60fps.mp4`, made by stream
  copy with `-map 0:v -bsf:v filter_units=discard=nonref -movflags +faststart`
  (drops the B-frames).
  - Changed 2026-12-09. The first version dropped by timestamp parity
    (`noise=drop=mod(round((pts-startpts)*tb*120)\,2)`), which needs a constant
    120 fps. The recording now keeps the camera's own frame times
    (`-fps_mode passthrough`), so the copy drops by frame type. See the spec,
    Recorder service, step 6.
  The server sends the 120 fps clip when `replay-rate` ≤ 25 and the copy
  otherwise (onn sticks show at most ~30 fps; spec, "Still to verify").
- **Commands:**
  - Existing: `START`, `RACE_STARTS`, `REPLAY`, `CANCEL`, `TEST`.
  - New: `PLAY_CLIP <url> <showings> <rate>`, sent on topic
    `replay-commands`.
  - Recorder settings travel on topic `replay-recorder-control`, and are
    accepted only when the WebSocket server marked them `"trusted": true`
    (they came from the trigger port).
- **RaceInfo keys the recorder sets:**
  - `_websocket_url = /derbynet/ws` (a path)
  - `_ws_trigger_port = 8020:127.0.0.1`
  - `replay-clip-mode = 1`

  It writes them through `extras/replay-recorder/raceinfo.php` (which includes
  the site's `local/config-database.inc` and `inc/data.inc`, and works for any
  DB type). `derbynet-replay-ctl --disable` clears all three.
- **Roles:**
  - Recorder actions require `TIMER_MESSAGE_PERMISSION` (the recorder logs in
    as `Timer`).
  - The setup page and its settings action require `SET_UP_PERMISSION`.
  - `video.php` and the preview page need no special role.
- **Ports:** ws-server listens on 127.0.0.1 only: 8010 (WebSocket, behind
  nginx at `/derbynet/ws`) and 8020 (trigger).
- **Failure rule:** nothing the recorder does may block the timer or a PHP
  request. A failed cut is reported and skipped.
- **Build-machine tools (devbox, 2026-12-06):** Debian 12. ffmpeg/ffprobe
  are a static 8.1 build in `~/.local/bin` (Debian 12's 5.1 lacks the `noise`
  expressions; the venue has 7.1). Python `websockets` 15.0.1 (user site),
  `node-ws` at `/usr/share/nodejs`, Node 24, PHP 8.2, ant, bats, shellcheck,
  actionlint. Target-only behaviour (VAAPI, v4l2, nginx) is verified on the
  venue PC in Tasks 10 and 11.
- **Free space:** below 2 GiB free in `video-directory`, the recorder reports
  trouble and stops writing clips. Replays then fail, rather than the disk
  that holds the race database filling up.

## Review Focus

1. **Camera unplugged mid-race:** ffmpeg exits. The recorder must restart it
   with backoff (1, 2, 4… up to 30 s), report trouble, skip replays, and
   recover by itself when the camera returns. It reopens by `by-id` path and
   reapplies 60 Hz.
2. **`REPLAY` without `RACE_STARTS`, or long after it:**
   - A heat whose gate didn't report gets a skipback-only window.
   - A `RACE_STARTS` older than `buffer_seconds` is ignored.
   - A `REPLAY` for a rerun after `CANCEL` cuts from the new start, not the old
     one.
3. **Event switch while running:** the coordinator switches to another event
   database. The recorder must notice (config-database.inc changes), rewrite
   its RaceInfo keys there, and write clips to the new `video-directory`.
4. **A browser on the Wi-Fi sending a forged control message** over the
   WebSocket must be ignored. The forged message carries `"trusted": true`, and
   ws-server must overwrite it with false.
5. **A display that missed the WebSocket connection** (it was booting during
   the heat) must not replay a stale clip later. `PLAY_CLIP` older than 30 s
   when it arrives is ignored, because the url carries the clip time.

Each item has a test in the owning task, marked **[RF n]**.

---

### Task 1: onn stick playback test (gate)

The one hardware result that could still change the design. No branch work.

**Files:**
- Create: `testing/replay/clip-playback-test.html`: a page with a full-window
  `<video>`, buttons for rate 25 / 50 / 100 %, and a frame counter from
  `requestVideoFrameCallback` that shows displayed fps.

- [ ] **Step 1:** On the venue PC, record 10 s of 720p120 with the encoder
  chain (Global Constraints) to `/var/www/html/derbynet/replay-test/clip.mp4`
  (`-movflags +faststart`). Copy the page there.
- [ ] **Step 2:** The user opens
  `http://172.20.102.10/derbynet/replay-test/clip-playback-test.html` on an onn
  stick, plays it at 25 % and 50 %, and reports whether it's smooth and the fps
  counter (expect ~30 and ~60).
- [ ] **Step 3:** Record the result in the spec's "Still to verify" section.
  Delete `replay-test/` from the venue PC.
- **Gate:** if the sticks stutter, stop and return to the user. The fallback
  (a pre-slowed 30 fps copy) changes the design. Otherwise continue.
- **Result (2026-12-06):** 25 % smooth, 50 % stuttered (24–44 % dropped). A
  60 fps copy made by dropping B-frames plays at 50 % with 0 % dropped. The user
  chose the 60 fps copy; the spec and Tasks 4 and 6 include it. Done.

### Task 2: Branch and the skipback work

**Files:**
- Modify: the files `origin/replay-dynamic-skipback` touches (see `git diff
  --stat master...origin/replay-dynamic-skipback`).

- [ ] **Step 1:** The branch already exists (worktree `~/wt-replay-recorder`,
  from `origin/master`, with these docs committed). Run
  `git cherry-pick origin/master..origin/replay-dynamic-skipback`. Drop the debug-logging
  commits (04094846, 1884edc7) if they don't apply cleanly.
- [ ] **Step 2:** Resolve the one conflict in
  `website/ajax/action.timer-message.inc`. Keep master's logic, and pass the
  parsed results to `send_replay_REPLAY($results)` at both call sites.
- [ ] **Step 3: Verify:**
  - `php -l` on every changed PHP file
  - `testing/js-syntax-check.sh`
  - With a PHP built-in server on a fresh database, `testing/simulate-replay.sh`
    shows `REPLAY` with a computed skipback when `replay-skipback=0`.
- [ ] **Step 4: Commit:** `replay: rebase dynamic skipback onto master`

### Task 3: WebSocket server: topics, trusted messages, path URLs

**Files:**
- Modify: `extras/websocket/ws-server.js`
- Modify: `website/js/message-poller.js`
- Create: `extras/websocket/test/ws-server.test.js`
- Create: `extras/websocket/package.json` (`"type": "commonjs"`, `test` script
  `node --test test/`). The `ws` module comes from Debian `node-ws`, so set
  `NODE_PATH=/usr/share/nodejs` in the test script.

**Interfaces:**
- Produces:
  - **Env:** `WS_HOST` (default `127.0.0.1`), `WS_PORT` (8010),
    `WS_TRIGGER_PORT` (8020).
  - **Subscribing:** a client sends `{"subscriber": s, "topics": [..]}`.
  - **Forwarding:** a message with `topic` goes only to clients whose topics
    include it. A message with no `topic` keeps today's prefix/recipient rules.
  - **Trust:** every message forwarded from a WebSocket client has
    `"trusted": false` set (overwriting what it sent). Trigger-port messages
    get `"trusted": true`.
  - **URLs:** the trigger's `url` may be a full URL or a bare path. It's routed
    by path either way (`new URL(url, 'http://x').pathname`).
  - **Browsers:** `message-poller.js` builds the URL from `location` when
    `g_websocket_url` starts with `/`: `ws:`/`wss:` from `location.protocol`,
    same host.

- [ ] **Step 1: Write failing tests** in `ws-server.test.js`. Start the server
  on random ports with the env vars.
  - A client subscribed to topic `replay-commands` gets a trigger message
    `{url:"/derbynet/ws", topic:"replay-commands", cmd:"REPLAY 4000 2 50"}`
    with `trusted === true`.
  - A client subscribed only to `other` doesn't get it.
  - A trigger `url` of `ws://h:8010/derbynet/ws` reaches clients on
    `/derbynet/ws`.
  - **[RF 4]** A client sending `{topic:"replay-recorder-control", trusted:true, ...}`
    → the recorder-topic client receives it with `trusted === false`.
- [ ] **Step 2:** Run `cd extras/websocket && npm test`. It should fail.
- [ ] **Step 3: Implement.** Keep the 30 s pings and the client listing.
- [ ] **Step 4:** Run `npm test`. It should pass. Run
  `testing/js-syntax-check.sh`.
- [ ] **Step 5: Commit:** `websocket: topic filtering, trusted trigger messages, path URLs`

### Task 4: Server: clip announcement, `PLAY_CLIP`, clip serving

**Files:**
- Create: `website/ajax/action.replay.clip.inc`
- Create: `website/video.php`
- Modify: `website/inc/replay.inc`
- Create: `testing/test-replay-clip.sh`

**Interfaces:**
- Produces:
  - **`action=replay.clip`** (`TIMER_MESSAGE_PERMISSION`). POST fields:
    `file` (basename only, no `/` or `..`), `heat` (name from `START`),
    `fps`, `duration_ms`.
    - It checks that the file exists in `video-directory`, then calls
      `send_replay_PLAY_CLIP($file)`.
    - It returns `json_success()` with `url`.
  - **`send_replay_PLAY_CLIP(string $file)`** sends
    `PLAY_CLIP <url> <replay-num-showings> <replay-rate>`.
    - It uses `<name>_60fps.mp4` instead of `$file` when `replay-rate` > 25 and
      that copy exists in `video-directory`; otherwise `$file`.
    - `$url` = `video.php/<rawurlencoded chosen file>?t=<unix time>`, relative
      to the site root.
  - **`send_replay_message` change:** it no longer drops commands in
    `REPLAY_TROUBLE` when `_ws_trigger_port` is set. Trouble only affects what
    the coordinator sees.
  - **`video.php/<file>`** serves a `.mp4` from `video-directory`:
    - `Content-Type: video/mp4` and `Accept-Ranges: bytes`
    - single-range `Range` requests (206 with `Content-Range`), 416 when out of
      range
    - 404 for a missing file or a path that escapes the directory
- Consumes: the trigger forwarding from Task 3.

- [ ] **Step 1: Write a failing `testing/test-replay-clip.sh`.**
  - Setup: a PHP built-in server on port 8781 with a scratch config, as
    `testing/mirror-pair.sh` does. `video-directory` is set to a temp dir
    holding a small `a.mp4`.
  - `replay.clip` without a Timer login → not authorized.
  - Logged in as Timer, `replay.clip file=a.mp4` → success with `url`
    containing `video.php/a.mp4`.
  - `file=../x.mp4` → failure.
  - With `a_60fps.mp4` also present: `replay-rate` 50 → the `PLAY_CLIP` URL
    names `a_60fps.mp4`; `replay-rate` 25 → `a.mp4`. With no copy present,
    rate 50 → `a.mp4`.
  - `curl -r 0-99 video.php/a.mp4` → 206 with 100 bytes.
  - `curl video.php/b.mp4` → 404.
  - With ws-server running and `_ws_trigger_port` set, a `node` listener
    script on topic `replay-commands` receives the `PLAY_CLIP` line.
- [ ] **Step 2:** Run it. It should fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Run it. It should pass. Run `php -l` on the new files.
- [ ] **Step 5: Commit:** `replay: clip announcement, PLAY_CLIP and video.php`

### Task 5: Server: recorder report, settings channel, preview

**Files:**
- Create: `website/ajax/action.replay.recorder-report.inc`
- Create: `website/ajax/action.replay.recorder-settings.inc`
- Create: `website/replay-preview.php`
- Modify: `website/inc/replay.inc`, `website/inc/json-replay.inc`
- Create: `testing/test-replay-recorder-api.sh`

**Interfaces:**
- Produces:
  - **`action=replay.recorder-report`** (`TIMER_MESSAGE_PERMISSION`). POST
    `report` = JSON with these keys:
    - `state`: `ok|trouble`
    - `trouble`: text
    - `fps`, `free_bytes`
    - `cameras`: `[{id, name, kind:"usb"|"rtsp"}]`
    - `formats`: `[{width, height, fps:[..]}]`
    - `controls`: `{name: {min, max, value}}`
    - `settings`: the camera settings file's contents
    - `preview`: bool

    It stores the JSON in RaceInfo `replay-recorder-report` and updates
    `replay_last_contact`, `replay_state` (CONNECTED, or TROUBLE with
    `replay_trouble`) and `replay_reported`. It returns
    `{record_after_ms, skipback_ms, preview_wanted}`, where `preview_wanted` is
    true if `replay-preview.php` was requested in the last 60 s (RaceInfo
    `replay-preview-requested` = unix time).
  - **`action=replay.recorder-settings`** (`SET_UP_PERMISSION`). POST
    `settings` = JSON (a partial camera settings object), and `save` = 0/1.
    It forwards
    `{topic:"replay-recorder-control", type:"settings", settings, save}`
    through `maybe_send_ws_trigger`, and fails if no trigger port is set.
    Also `command` = `rescan|test` sends `{type:"rescan"}`, or calls
    `send_replay_TEST()`.
  - **`replay-preview.php`** (no role) writes `replay-preview-requested`, then
    serves `/dev/shm/derbynet-replay/preview.jpg`. It sends no-store headers,
    and a 1×1 gray JPEG if the file is missing or older than 5 s.
  - **Coordinator status:** `json-replay.inc` shows the recorder's `fps` and
    free space in the replay status line when a report exists.

- [ ] **Step 1: Write a failing `testing/test-replay-recorder-api.sh`** (same
  server setup as Task 4):
  - A report as Timer → `replay_state` = 2, and the response has
    `record_after_ms` = the `replay-record-after` setting.
  - A report with `state:"trouble"` → the coordinator poll's replay status
    starts with `TROUBLE:`.
  - `recorder-settings` as Timer → not authorized.
  - `recorder-settings` as RaceCoordinator → a ws listener on
    `replay-recorder-control` gets `type:"settings"`, `trusted:true`.
  - After a GET of `replay-preview.php`, the next report response has
    `preview_wanted` true.
- [ ] **Step 2:** Run it. It should fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Run it. It should pass.
- [ ] **Step 5: Commit:** `replay: recorder report, settings channel and preview`

### Task 6: Recorder core: pipeline, segment buffer, cutting

**Files:**
- Create: `extras/replay-recorder/derbynet_replay/{__init__,config,pipeline,buffer,cutter,camera}.py`
- Create: `extras/replay-recorder/tests/test_{pipeline,buffer,cutter,camera}.py`

**Interfaces:**
- Produces:
  - **`config.load(path) -> Config`**, from the INI file
    `/etc/derbynet-replay.conf`:
    - `server_url`, `timer_user` (Timer), `timer_password`
    - `website_dir` (`/var/www/html/derbynet`)
    - `state_dir` (`/var/lib/derbynet-replay`)
    - `shm_dir` (`/dev/shm/derbynet-replay`)
  - **`camera.load_settings(state_dir) -> dict`** and
    **`camera.save_settings(state_dir, dict)`**, using `camera.json`. Defaults:
    - `source:{kind:"usb", device:<by-id path>}`
    - `width:1280, height:720, fps:120`
    - `exposure:20, gain:128, white_balance:"auto", mains_hz:60`
    - `buffer_seconds:30`
    - `latency_ms:0`
    - `encoder:"vaapi"` (`"software"` = libx264 ultrafast; `"copy"` for RTSP)
  - **`camera.list_usb() -> list[dict]`**, from `/dev/v4l/by-id/*-video-index0`.
  - **`camera.formats(device) -> list[dict]`** and
    **`camera.controls(device) -> dict`**, parsing `v4l2-ctl
    --list-formats-ext` and `-l` output.
  - **`camera.apply_controls(device, settings)`** runs `v4l2-ctl -c`, setting
    `power_line_frequency` from `mains_hz` (60 → 2, 50 → 1) and manual
    exposure.
  - **`pipeline.ffmpeg_args(settings, seg_dir) -> list[str]`** builds the
    encoder chain from Global Constraints for `usb` + `vaapi`, then:
    `-f segment -segment_time 1 -segment_format mpegts -reset_timestamps 1 -strftime 0 <seg_dir>/seg%06d.ts`.
    - Source `kind:"test"` uses lavfi `testsrc2=size=1280x720:rate=120`, the
      source for tests.
  - **`buffer.SegmentIndex(seg_dir, keep_seconds)`**:
    - `.scan(now: float)`: records new segment files with `now` as their start
      time and deletes the oldest ones beyond `keep_seconds`
    - `.covering(start: float, end: float) -> list[Path]`
  - **`cutter.window(race_start: float|None, replay_at: float, skipback_ms: int, record_after_ms: int, buffer_seconds: int) -> tuple[float, float]`**
    implements the cut window from Global Constraints:
    - `race_start` is ignored if older than `buffer_seconds`
    - 500 ms pre-roll
  - **`cutter.cut(segments: list[Path], out: Path) -> None`** runs the ffmpeg
    concat demuxer with `-c copy -movflags +faststart` and raises
    `CutError` on failure.
  - **`cutter.half_rate(clip: Path) -> Path`** writes `<stem>_60fps.mp4` with
    the stream-copy drop from Global Constraints and returns its path; raises
    `CutError` on failure.

- [ ] **Step 1: Write failing pytest tests:**
  - `ffmpeg_args` for the default settings contains `scale_vaapi=format=nv12`,
    `h264_vaapi`, `-g 30`, `-bf 1`, `-framerate 120` and the by-id device.
    The software encoder (tests) uses
    `libx264 -bf 1 -x264-params b-pyramid=none:b-adapt=0:scenecut=0 -g 30`:
    without `b-adapt=0` x264 may place two P-frames in a row, and dropping
    one breaks the frames that reference it.
  - `formats()` parses a captured `--list-formats-ext` fixture (the ELP's
    output in `tests/fixtures/elp-formats.txt`, from the spec's camera test)
    into a list that includes 1280×720 with 120 in `fps`.
  - `window(10.0, 14.0, 4000, 1000, 30)` == `(9.5, 15.0)`.
  - `window(None, 14.0, 4000, 1000, 30)` == `(10.0, 15.0)`.
  - **[RF 2]** `window(-30.0, 14.0, 4000, 1000, 30)` ignores the stale start
    → `(10.0, 15.0)`.
  - `SegmentIndex` keeps 30 of 40 files, and `covering(9.5, 15.0)` returns the
    segments that overlap it, in order.
  - `cut()` on three segments made by `ffmpeg -f lavfi testsrc2` writes an MP4
    whose duration is within 0.1 s of the total (needs ffmpeg on the build
    machine).
  - `half_rate()` on a 2 s 120 fps clip made by `cut()` from segments encoded
    with the test encoder settings gives 120 frames, and each frame's `framemd5` equals that of frame 2·i of
    the full clip (no broken references).
- [ ] **Step 2:** Run `python3 -m pytest extras/replay-recorder/tests`. It
  should fail.
- [ ] **Step 3: Implement.** Use only the stdlib. Shell out to `ffmpeg` and
  `v4l2-ctl`, and never pass them a string through a shell.
- [ ] **Step 4:** Run the tests. They should pass.
- [ ] **Step 5: Commit:** `replay-recorder: pipeline, segment buffer and cutting`

### Task 7: Recorder service: commands, reporting, clips

**Files:**
- Create: `extras/replay-recorder/derbynet_replay/{service,server,raceinfo_client}.py`
- Create: `extras/replay-recorder/derbynet-replay` (entry point)
- Create: `extras/replay-recorder/raceinfo.php`
- Create: `extras/replay-recorder/tests/test_service.py`
- Create: `testing/test-replay-recorder.sh`

**Interfaces:**
- Consumes: Tasks 3, 4 and 5, and the Task 6 modules.
- Produces:
  - **CLI:**
    - `derbynet-replay [--config FILE]` runs the service.
    - `derbynet-replay --status` prints the last report as JSON.
  - **`raceinfo.php`:** `php raceinfo.php get KEY` and
    `php raceinfo.php set KEY VALUE` against the site's active database.
    `get video-directory` gives the clip directory.
  - **`server.Session`:**
    - `.login()` calls `role.login` as Timer.
    - `.report(dict) -> dict`, every 2 s, returning the settings from Task 5.
    - `.announce(file, heat, fps, duration_ms)`, called after both
      `cutter.cut` and `cutter.half_rate` finish. If `half_rate` fails, it
      announces the clip anyway and reports trouble.
  - **`service.Recorder`**, an asyncio main loop:
    - It supervises ffmpeg and restarts it with backoff.
    - It scans segments every 0.25 s.
    - It's a websockets client on `ws://127.0.0.1:8010/derbynet/ws`,
      subscribed to `replay-commands` and `replay-recorder-control`.
    - It handles `START`, `RACE_STARTS`, `REPLAY`, `CANCEL` and `TEST`.
      - `TEST` cuts the last skipback window and announces it as
        `test_<time>.mp4`.
    - It applies trusted settings messages: control changes live, a source or
      mode change restarts ffmpeg, and `save` writes `camera.json`.
    - It checks the active database (the mtime and contents of
      `local/config-database.inc`) every 5 s and writes the three RaceInfo
      keys whenever that changes.
    - It runs the free-space check.
    - It sets ffmpeg's niceness to 5.
- **States reported:**
  - `ok`
  - `trouble` with one of: `camera missing`, `ffmpeg restarting`,
    `low frame rate <n>` (below 110 for 10 s), `cut failed`,
    `disk below 2 GiB`

- [ ] **Step 1: Write failing unit tests (pytest) with fake ffmpeg and server
  objects:**
  - `RACE_STARTS` then `REPLAY 4000 2 50` → one cut with the Task 6 window,
    and one `announce`.
  - `CANCEL` between them → no cut.
  - A settings message with `trusted:false` → ignored.
  - **[RF 4]** The same message with `trusted:true` → controls applied.
  - **[RF 1]** The fake ffmpeg exits → restart delays of 1, 2, 4 s, the report
    says `trouble`/`ffmpeg restarting`, `REPLAY` during it → no cut, no
    announce. After a restart succeeds → `ok`.
  - **[RF 3]** `config-database.inc` rewritten to another sqlite path →
    `raceinfo.php set` is called for all three keys against the new database,
    and the next clip goes to the new `video-directory`.
  - A free-space stub at 1 GiB → `trouble`, and `REPLAY` writes no clip.
- [ ] **Step 2: Write a failing `testing/test-replay-recorder.sh`** (end to
  end, on the build machine, with no camera or VAAPI):
  - Start: a PHP built-in server, `ws-server.js` (Task 3 env), and the
    recorder with `camera.json` `source:{kind:"test"}, encoder:"software"`.
  - Wait for `replay_state` = 2, and check that RaceInfo `_websocket_url` =
    `/derbynet/ws` and `replay-clip-mode` = 1.
  - Drive a heat with `testing/post-timer-log.sh` or `timer-message` actions
    (`STARTED`, then `FINISHED` with results).
  - Within 5 s, an MP4 and its `_60fps.mp4` copy appear in `video-directory`,
    and a node listener receives `PLAY_CLIP` with the copy's URL (default
    `replay-rate` 50).
  - `ffprobe` duration ≥ race time + 1 s.
- [ ] **Step 3:** Run both. They should fail.
- [ ] **Step 4: Implement.**
- [ ] **Step 5:** Run both. They should pass.
- [ ] **Step 6: Commit:** `replay-recorder: service, reporting and clip announcement`

### Task 8: `replay.php` clip mode

**Files:**
- Modify: `website/replay.php`
- Create: `website/js/replay-clip-player.js`
- Create: `testing/puppeteer/replay-clip-test.js`

**Interfaces:**
- Consumes: `PLAY_CLIP` (Task 4) and RaceInfo `replay-clip-mode`.
- Produces: when `read_raceinfo('replay-clip-mode')` is true, `replay.php`
  works as follows.
  - **What it doesn't do:** no camera picker, no `getUserMedia` or
    `RemoteCamera`, no `CircularFrameBuffer`, and no `replay.message` polling.
  - **What it keeps:** the interior kiosk iframe.
  - **Listening:** it listens on the `replay-commands` topic.
  - **`PLAY_CLIP url showings rate`:**
    1. It shows a full-window `<video>`.
    2. It posts `replay-started` to the interior page.
    3. It plays `showings` times at `playbackRate = rate/100`.
    4. It hides the video and posts `replay-ended`.
  - **It ignores** `REPLAY`, `RACE_STARTS` and `START`.
  - **[RF 5]** It ignores a `PLAY_CLIP` whose `t=` is more than 30 s older than
    the page's clock.
  - **A load error** (404, decode) hides the video and posts `replay-ended`,
    so the kiosk page is never left covered.
  - **Unchanged:** without clip mode, `replay.php` behaves exactly as before.

- [ ] **Step 1: Write a failing puppeteer test** in the style of
  `testing/puppeteer/coordinator-test.js` (`fake-ajax.js`, `assert.js`).
  Inject a fake `MessagePoller` that delivers:
  - `PLAY_CLIP video.php/a.mp4?t=<now> 2 25` → a video element is visible
    with `playbackRate` 0.25, and the interior frame receives
    `replay-started`, then `replay-ended` after two `ended` events.
  - `PLAY_CLIP` with `t=<now-60>` → nothing shown.
  - A clip URL that 404s → `replay-ended` posted and the video hidden.
  - Without clip mode, the page still creates `CircularFrameBuffer` (existing
    behaviour).
- [ ] **Step 2:** Run it. It should fail.
- [ ] **Step 3: Implement.** Keep the clip player in
  `replay-clip-player.js`, and only switch between the modes in
  `replay.php`.
- [ ] **Step 4:** Run the puppeteer test and `testing/js-syntax-check.sh`.
  Both should pass.
- [ ] **Step 5: Commit:** `replay: clip mode in replay.php`

### Task 9: Camera setup page and preview

**Files:**
- Create: `website/replay-setup.php`
- Create: `website/js/replay-setup.js`
- Create: `website/css/replay-setup.css`
- Modify: `website/settings.php` (link to the setup page in the replay section
  when a recorder report exists)
- Modify: `extras/replay-recorder/derbynet_replay/service.py`,
  `pipeline.py` (preview output)
- Modify: `extras/replay-recorder/tests/test_pipeline.py`,
  `testing/puppeteer/` (new `replay-setup-test.js`)

**Interfaces:**
- Consumes: the Task 5 actions and report, and the Task 7 control handling.
- Produces:
  - **The page,** laid out as in the spec's sketch:
    - The camera `<select>` comes from `cameras`, plus an "RTSP…" option that
      shows the address, transport and latency fields.
    - The mode `<select>` comes from `formats`.
    - Sliders come from `controls` (USB only): exposure (shown in ms =
      value/10), gain, white balance, and mains 50/60.
    - Buttons: Rescan, Test replay, Save.
    - A status line: state, fps, free GB, trouble.
  - **Behaviour:**
    - Changes post `replay.recorder-settings` with `save=0` right away,
      debounced 300 ms. Save posts `save=1`.
    - The preview `<img>` reloads `replay-preview.php?<n>` every 200 ms while
      the page is visible.
  - **Recorder preview:** when the report response says `preview_wanted`, the
    recorder starts a preview. `pipeline.preview_args(settings, shm_dir)` adds
    a second output to the running pipeline:
    - USB: `-map 0:v -c:v copy -f image2 -update 1 <shm>/preview.jpg`. It
      stream-copies the camera's own JPEG packets (decoding applies only to
      the encoded output), overwriting one file at 120 fps: about 8 MB/s to
      tmpfs and no CPU. A stream copy can't drop frames, so there's no `-r`.
      The page samples the file at 5 Hz.
    - RTSP: a VAAPI decode at 5 fps.

    The preview stops 60 s after `preview_wanted` goes false. A preview change
    may restart ffmpeg (about 2 s), which is acceptable before the race.

- [ ] **Step 1: Write failing tests:**
  - pytest: `preview_args` for USB writes `preview.jpg` with `-c:v copy`,
    `-update 1` and no `-r`.
  - Puppeteer, with fake ajax returning a report:
    - The ELP and an RTSP option are listed.
    - Moving exposure posts `settings={"exposure":15}`, `save=0`.
    - Save posts `save=1`.
    - Test replay posts `command=test`.
- [ ] **Step 2:** Run them. They should fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Run them. They should pass. On the venue PC after Task 10,
  measure CPU during preview with `top -b -n 5`. It must stay below 80 % of
  one core in total for ffmpeg.
- [ ] **Step 5: Commit:** `replay: camera setup page with live preview`

### Task 10: Packaging and venue install

**Files:**
- Create: `installer/debian/replay/{control,conffiles,postinst,prerm}`
- Create: `extras/replay-recorder/systemd/{derbynet-replay.service,derbynet-replay-ws.service}`
- Create: `extras/replay-recorder/nginx/replay-websocket.snippet`
- Create: `extras/replay-recorder/derbynet-replay-ctl`
- Create: `extras/replay-recorder/README.md`
- Modify: `installer/debian/build.xml` (a `dist.debian` builds
  `derbynet-replay_*.deb`)
- Modify: `.github/workflows/venue-server-deb.yml` (publish
  `derbynet-replay-venue.deb` and its `.sha256`)
- Modify: `extras/venue/derby-update` (install or upgrade it when the asset
  exists and the package is installed or `--with-replay` is given)
- Modify: `extras/venue/tests/*.bats`, `extras/venue/README.md`
- Modify: `docs/superpowers/specs/2026-11-27-replay-recorder-design.md`
  (nginx instead of Apache)

**Interfaces:**
- **`control`:**
  - `Package: derbynet-replay`
  - `Depends: derbynet-server, python3 (>= 3.11), python3-websockets, ffmpeg, v4l-utils, nodejs, node-ws, i965-va-driver | intel-media-va-driver, php-cli`
  - `Enhances: derbynet-server`
- **`postinst`:**
  - Creates the system user `derbynet-replay` (groups `video`, `render`,
    `www-data`).
  - Creates `/var/lib/derbynet-replay`.
  - Installs `/etc/nginx/derbynet/replay-websocket.snippet`:
    `location /derbynet/ws { proxy_pass http://127.0.0.1:8010; proxy_http_version 1.1; proxy_set_header Upgrade $http_upgrade; proxy_set_header Connection "upgrade"; proxy_read_timeout 1h; }`
  - Adds `include derbynet/replay-websocket.snippet;` before the
    `location / {` line in `sites-available/default` if it's missing, then
    runs `nginx -t && nginx -s reload`.
  - Enables both units.
  - `/etc/derbynet-replay.conf` is a conffile (mode 0640
    `root:derbynet-replay`).
- **`prerm` (remove):** runs `derbynet-replay-ctl --disable` (clears the three
  RaceInfo keys), removes the include line, and reloads nginx.
- **Units:**
  - **`derbynet-replay-ws.service`:**
    `ExecStart=/usr/bin/node /usr/share/derbynet-replay/ws-server.js` with
    `Environment=NODE_PATH=/usr/share/nodejs`, `User=derbynet-replay`,
    `Restart=always`, `Nice=5`.
  - **`derbynet-replay.service`:** `After=derbynet-replay-ws.service`,
    `ExecStart=/usr/share/derbynet-replay/derbynet-replay`,
    `User=derbynet-replay`, `Restart=always`, `RestartSec=3`, `Nice=5`,
    `IOSchedulingClass=idle`,
    `ConditionPathExists=/etc/derbynet-replay.conf`.
- **`derbynet-replay-ctl`:**
  - `status`
  - `enable` / `disable` (the units plus the RaceInfo keys)
  - `still FILE` (save one camera frame)
  - `test`

- [ ] **Step 1: Write failing bats tests** (with stubs, like the existing
  ones):
  - `derby-update` downloads and installs `derbynet-replay-venue.deb` when the
    package is installed.
  - It skips it when not installed and no `--with-replay`.
  - The postinst include step is idempotent: run twice, one include line.
- [ ] **Step 2:** Run `bats extras/venue/tests`. It should fail.
- [ ] **Step 3: Implement.** Build locally with
  `ant -f installer/debian/build.xml dist.debian`, and check that
  `dpkg-deb -c` lists the files above.
- [ ] **Step 4: Verify:**
  `bats extras/venue/tests && shellcheck extras/venue/derby-update extras/replay-recorder/derbynet-replay-ctl installer/debian/replay/postinst installer/debian/replay/prerm && actionlint .github/workflows/venue-server-deb.yml`
- [ ] **Step 5:** Install the built .deb on the venue PC (with the user's
  go-ahead). Then check:
  - `systemctl is-active derbynet-replay derbynet-replay-ws`
  - `curl -i -N -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' http://172.20.102.10/derbynet/ws`
    → `101`
  - `derbynet-replay --status` → `ok`, fps ≈ 120
- [ ] **Step 6: Commit:** `replay: derbynet-replay package and venue install`

### Task 11: Venue hardware check (gate for race day)

Manual, on the venue PC with the ELP, the LED panel and an onn stick. The user
does the physical steps.

- [ ] **Step 1:** Mount the camera and light. On the setup page, set exposure
  to the shortest usable value (aim for 1–2 ms) and adjust focus, then Save.
  Record the values in `extras/replay-recorder/README.md`.
- [ ] **Step 2:** Run 20 heats with the race simulator
  (`feature/race-simulator-v2` or `testing/run-scout-heats.sh`), plus one with
  the real timer and gate. Have two replay displays open (an onn stick and a
  laptop).
- [ ] **Step 3: Record:**
  - time from `FINISHED` to `PLAY_CLIP` (from the journal)
  - recorder fps
  - venue PC load (`uptime`) and free RAM
  - that the clip includes the gate opening when `RACE_STARTS` arrived
- [ ] **Step 4: [RF 1]** Unplug the camera during a heat → the coordinator
  shows replay trouble, racing continues, and replugging recovers within 30 s.
- [ ] **Step 5:** Commit the README notes. **Gate:** report the numbers to the
  user before starting Task 12.

### Task 12: Archive: `ReplayClips` and heat linking (target)

**Files:**
- Create: `website/sql/sqlite/replay-clips-table.inc`,
  `website/sql/access/replay-clips-table.inc`
- Create: `website/inc/replay-clips.inc`
- Modify: `website/ajax/action.replay.clip.inc`, `website/inc/replay.inc`
  (remember the heat at `REPLAY`)
- Create: `testing/test-replay-archive.sh`

**Interfaces:**
- **Table `ReplayClips`:**
  - `clipid` INTEGER PRIMARY KEY
  - `roundid`, `heat` INTEGER
  - `file` VARCHAR(200)
  - `created` (unix time)
  - `fps` INTEGER, `duration_ms` INTEGER
  - `linked` INTEGER
  - `all_zero` INTEGER

  It's created on demand like `Kiosks` (`run_sql_script('replay-clips-table')`
  on first use).
- **At `send_replay_REPLAY`:** store `replay-pending = <roundid>:<heat>:<all_zero 0/1>`
  in RaceInfo. `replay.clip` reads it, inserts the row, and sets `linked=1`
  (and `linked=0` on older clips of that roundid/heat) unless `all_zero`.
- **`record_clip(int $roundid, int $heat, string $file, int $fps, int $duration_ms, bool $all_zero): int`**
  in `replay-clips.inc`.

- [ ] **Step 1: Write a failing `testing/test-replay-archive.sh`:**
  - One heat → one linked row.
  - A rerun of the same heat → two rows, only the newest linked.
  - A heat reported all zeros → a row with `all_zero=1`, `linked=0`.
  - `TEST` clips → no row.
- [ ] **Step 2:** Run it. It should fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Run it. It should pass.
- [ ] **Step 5: Commit:** `replay: clip archive linked to heats`

### Task 13: RTSP source (target)

**Files:**
- Modify: `extras/replay-recorder/derbynet_replay/{pipeline,camera,service}.py`
  and their tests
- Create: `testing/rtsp/mediamtx.yml`
- Create: `testing/test-replay-rtsp.sh`

**Interfaces:**
- **Settings:** `source:{kind:"rtsp", url, transport:"tcp"|"udp", latency_ms}`.
  The camera login lives in the URL and is never logged or reported. The
  report shows the URL with the password replaced by `***`.
- **`ffmpeg_args`** for RTSP:
  `-rtsp_transport <t> -i <url> -c:v copy -an -f segment ...`
  (same segment options).
- **The cut window** shifts by `latency_ms` (both ends later).
- **Dropouts** use the same restart and backoff as USB, reporting
  `trouble`/`camera missing`.

- [ ] **Step 1: Write failing tests:**
  - pytest: `ffmpeg_args` for RTSP uses `-c:v copy` and `-rtsp_transport tcp`.
  - pytest: `window` with `latency_ms=800` shifts both ends by 0.8 s.
  - pytest: the reported settings mask the password.
  - `test-replay-rtsp.sh`: run MediaMTX with an ffmpeg publisher looping a
    30 fps H.264 clip, then the recorder with that RTSP URL. A heat produces a
    clip. Killing MediaMTX → trouble; restarting it → `ok`.
- [ ] **Step 2:** Run them. They should fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Run them. They should pass. Then test with a phone RTSP camera
  app on the venue LAN (manual; record the result in the README).
- [ ] **Step 5: Commit:** `replay-recorder: RTSP camera source`

### Task 14: Handoff

- [ ] **Step 1:** Update `extras/replay-recorder/README.md` (install, setup
  page, troubleshooting, known limitations from the spec), and the spec's
  status and "Still to verify".
- [ ] **Step 2:** Add a replay section to
  `docs/superpowers/specs/2026-11-28-next-race-handoff.md`: race-day on/off
  steps, `derbynet-replay-ctl`, and what to do when replay shows trouble.
- [ ] **Step 3:** Open the PR into `venue`. Note which parts are candidates
  for upstream: ws-server topics and trust, path URLs, `video.php`, clip mode,
  and the RTSP answer to issue #303.
- [ ] **Step 4: Commit:** `replay: handoff notes`
