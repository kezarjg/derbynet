# Replay recorder on the venue PC — design

Date: 2026-11-27
Status: draft, awaiting approval (open questions resolved 2026-11-28)
Related: `2026-11-27-venue-cloud-mirror-design.md` (the venue PC and the
mirror), and a planned kiosk app for the onn streaming sticks, which depends on
this design.

## Why

Room displays are onn Google TV sticks. Today every replay display records the
video itself: it opens its own WebRTC stream from the camera and keeps raw
frames in a rolling buffer (`website/js/circular-frame-buffer.js`, about 37 MB
per second at 640×480 and 30 fps). The sticks are too weak for this. Separately,
the 30 fps Logitech C920 makes choppy slow motion.

The camera exists for two things only:
1. **Slow-motion replay** of each heat on the room displays.
2. **An archive** so families can rewatch heats later.

## Goals

- After each heat, every replay display shows a smooth slow-motion replay of
  the finish, starting within a couple of seconds of the result.
- Recording happens on the **venue PC** (which sits at the finish line), never
  on the displays. Displays only play finished clips.
- Every clip is saved on the venue PC, labelled by round and heat, so the
  archive can be shared with families after the event.
- Works with a 120 fps USB camera (the planned hardware), the existing C920 (for
  development), and an RTSP/IP camera (fallback, upstream issue #303).
- **Optional and additive:** the existing browser replay (`replay.php` with
  `camera.php`) keeps working unchanged for anyone not running the recorder.
  This keeps the route to upstream open.

## Non-goals

- Clips on the Swarm mirror (decided 2026-11-28: keep them off for now). The
  archive is shared after the event instead, for example as a shared folder
  link.
- A live camera feed on displays between heats.
- More than one camera at a time.
- Editing or trimming clips by hand.

## Anti-goals

- A recorder problem delays results or holds up racing. Replay is a nice-to-have,
  and a missing replay is better than a stuck heat.
- Displays start buffering or decoding a live stream again.

## Hardware (decided)

- **Camera (ordered 2026-11-28):** ELP High Speed Global Shutter USB3.0 Zoom
  Camera, model **ELP-U3GS0234C-TIB2812**. Color 1/2.6" AR0234 global-shutter
  sensor, UVC, with a 2.8–12mm CS-mount varifocal lens and set screws that lock
  zoom and focus. Its listed MJPEG modes are 1280×720 at 200 fps and
  1920×1200/1080p at 120 fps on USB 3. The listing claims the same MJPEG rates
  on USB 2, but a reviewer reports drops, so plan on a USB 3 port.
  - **Planned mode: 1280×720 MJPEG at 120 fps.** That's 30 fps on screen at
    quarter speed, with more light per frame and better image quality than
    200 fps. 200 fps stays available.
  - The cable is 1.5 m and may be permanently attached. Placing the PC farther
    than that from the camera needs an **active (powered) USB 3 extension**.
  - No mount is included. It needs a 1/4" tripod clamp or arm above the finish.
  - The return window runs until 2027-01-31, so test it before then.
  - The C920 (30 fps) stays as a development and backup camera.
- **Light:** a flicker-free, diffused, daylight (about 5600K), dimmable LED video
  panel on USB-C or battery. It sits above and slightly in front of the finish,
  angled down. Add a second panel if one side is in shadow.
- **Venue PC:** headless Linux at the finish line, on battery, running the
  DerbyNet server, the timer service and this recorder.

## How replay works today (from the code)

- The timer reports to `action.timer-message.inc`. The server sends replay
  commands through `inc/replay.inc` (`send_replay_message`): `RACE_STARTS`,
  `REPLAY`, `CANCEL`, `HELLO`, with arguments `[skipback ms] [showings]
  [rate %]`. Commands go out on the WebSocket topic `replay-commands`, or to a
  `replay_queue` file under the home directory when WebSocket isn't available.
- The server treats replay as one connected client: `replay_state`,
  `replay_last_contact` (10 s timeout), `replay_reported`, `replay_trouble`.
- The branch `replay-dynamic-skipback` sets the skipback from the actual race
  time (excluding DNFs), with configurable post-trigger recording, and adds
  coordinator settings for duration, showings and speed. **This branch
  conflicts with current upstream** in `action.timer-message.inc`.
- Archive: `action.video.upload.inc` saves files into `video-directory` under
  the uploaded filename. The `roundid` it receives is ignored, so nothing links
  clips to heats today. It has **no permission check** (`TODO Protect against
  unauthorized uploads`). The `upload-videos` setting turns it on.
- The queue-file fallback has a single reader: each `replay.message` poll
  empties the queue (`drain_queue`). Replay status is also a single slot. Only
  the WebSocket path (`extras/websocket/ws-server.js`) delivers each command to
  every listener.

## Approaches considered

- **A. A dedicated recorder service on the venue PC (chosen).** It's built on
  ffmpeg or GStreamer, holds a rolling buffer, cuts an MP4 per heat, and the
  displays play the file. It's the reliable, low-overhead way to capture 120 fps.
- **B. Run the browser recorder on the venue PC** (a hidden browser on
  `replay.php`). It reuses more code, but browser capture at 120 fps is fragile
  and gives little control over frame rate and exposure. Rejected.
- **C. Keep recording on the displays** with the compressed chunk buffer.
  Rejected, because the sticks are the bottleneck.

## Design

### Recorder service (venue PC)

A systemd service in `extras/` (for example `extras/replay-recorder/`). For this
setup it replaces the headless camera from the unmerged `headless-camera`
branch. A control script in the style of that branch's `camera-ctl` manages
it.

- **Source:** configurable. Either a V4L2 device (`/dev/video0`) or an RTSP URL.
  For USB, it asks the camera for its best MJPEG mode (resolution and frame rate
  set in config) and locks the exposure at 1/120 s or shorter. Automatic
  exposure is off, to stay in step with mains flicker and keep cars sharp.
- **Rolling buffer:** it keeps the last ~20 s of video in compressed form (the
  camera's own MJPEG frames, or the RTSP stream's encoded packets) with
  timestamps. Nothing is decoded until a clip is cut.
- **On `RACE_STARTS`:** it notes the start time and keeps recording.
- **On `REPLAY [skipback] [showings] [rate]`:** it waits for the post-trigger
  window, then cuts from `now - skipback` to the end. It encodes a **normal-speed
  H.264 MP4** (baseline or main profile, which the sticks decode in hardware)
  that keeps the full frame rate, and saves it to `video-directory` named by
  round and heat.
- **Clip announcement:** it tells the server about the new clip (round, heat,
  file, frame rate). The server then sends displays a new command (below).
- **Status:** it plays the role of the "connected replay client". It sends the
  heartbeat and status (`replay_last_contact`, `replay_reported`,
  `replay_trouble`), so the coordinator sees whether replay is healthy.
- **RTSP delay:** a per-source `latency_ms` setting shifts the cut window to
  make up for an IP camera's stream delay. It's 0 for USB.
- **Failure:** if the camera disappears or a cut fails, the recorder reports
  trouble and skips that replay. It never blocks the timer or the server.

### Server changes (small, backward compatible)

- **The venue PC runs DerbyNet's WebSocket server** (`extras/websocket/ws-server.js`,
  with `_websocket_url` set), so the recorder and every display all receive
  each command. The queue-file fallback isn't used with the recorder.
- **One replay mode per event:** with the recorder running, it's the only
  replay status source. Browser recording (`replay.php` with its own buffer) is
  for events without the recorder. The two don't run at the same time.
- **Clip labelling:** the server records which round and heat just finished
  when it sends `REPLAY`, and the recorder's announcement is matched to it.
  Clips are stored in a new table (clip → round, heat, file, time). Every clip
  is kept. If a heat is rerun, the **newest clip** is the one linked to the
  heat, and older ones stay in the archive unlinked. Heats the timer reported
  as all zeros still get a clip, but it's marked as such and not linked.

- A new replay command, e.g. `PLAY_CLIP <url> <showings> <rate>`, sent after
  the recorder announces a clip.
- When no recorder is running, the server behaves exactly as today. Browser
  replay displays ignore `PLAY_CLIP`, and clip-playing displays ignore `REPLAY`
  (they don't record).
- **A new clip-announcement action** that requires the Timer role's
  permission (the recorder logs in like the timer does). `video.upload` is left
  as it is, so browser replay uploads keep working.
- **Base branch:** `master` plus the `replay-dynamic-skipback` work rebased onto
  it (the only conflict is one hunk in `action.timer-message.inc`). The recorder
  uses its skipback and coordinator settings. The unmerged `headless-camera` and
  `compressed-chunk-buffer` branches aren't prerequisites. The recorder copies
  `camera-ctl`'s conventions for its own control script.

### Displays (decided: keep today's replay.php behaviour)

Today `replay.php` wraps a normal kiosk page in an iframe (`#interior`, carrying
the kiosk's `address`), so the coordinator still assigns what that screen shows.
On a replay it lays the replay full-screen over the kiosk page, posts
`replay-started` to the interior page, then hides the replay and posts
`replay-ended`. **This stays exactly as it is.** Only the recording is
replaced:

- In clip mode, `replay.php` neither opens a camera stream nor keeps a frame
  buffer. On `PLAY_CLIP` it shows a full-window `<video>` over the interior
  kiosk page, plays the MP4 `showings` times at `playbackRate` = the configured
  rate, then hides it. The same `replay-started` / `replay-ended` messages go
  to the interior page.
- Displays that should show replays open `replay.php` (with their kiosk
  `address`) instead of `kiosk.php`. Others use `kiosk.php` as usual.
- Slow motion is done at playback, so one file serves every display and the
  archive.
- The planned onn kiosk app opens `replay.php` like a browser would. Native
  clip playback is the app's own design decision.
- Because 120 fps footage is slowed at playback, quarter speed shows about 30
  frames per second on screen. That's smooth.

### Archive

- Clips stay in `video-directory` on the venue PC, labelled by round and heat
  (and recorded in the clip table). They're a few MB each, a few hundred MB for
  a whole race.
- After the event, the archive is shared with families outside DerbyNet (for
  example as a shared folder link). Putting clips on the mirror is deferred. If
  that's done later, it needs a privacy decision (a family code, or public).

## Calls made by Claude (not discussed with the user)

- Slow motion is applied at playback (`playbackRate`), not baked into the file.
  One normal-speed clip serves the room and the archive.
- The buffer holds compressed frames, with no decoding until a clip is cut.
  This keeps the venue PC's load low at 120 fps.
- A new `PLAY_CLIP` command rather than changing `REPLAY`, so existing browser
  replay is untouched.

## Left to the builder

- ffmpeg or GStreamer, and the language of the service (Python fits the
  existing headless-camera tooling).
- How the recorder receives replay commands (the WebSocket topic or the queue
  file) and how it announces clips (a new action, or reusing `video.upload`).
- Clip naming and the exact page/mode for clip-playing displays.
- How to set exposure and frame rate on the chosen camera (`v4l2-ctl`).

## Open questions to verify with hardware

- Run `v4l2-ctl --list-formats-ext` against the ELP camera on arrival (due
  2026-12-01) to see its real modes.
- Whether the ELP camera really delivers 120 fps MJPEG at 720p on the venue
  PC under the planned light. To check with a quick throwaway test before
  relying on it.
- Whether onn sticks play 120 fps H.264 clips smoothly at reduced
  `playbackRate`. If not, the recorder can also produce a pre-slowed 30 fps
  version.
