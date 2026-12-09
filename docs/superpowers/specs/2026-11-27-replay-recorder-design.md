# Replay recorder add-on — design

Date: 2026-11-27, revised 2026-12-05 after the camera arrived and was tested
Status: v3 approved by the user 2026-12-05 (v3 adds the camera setup page and RTSP)
Related: `2026-11-27-venue-cloud-mirror-design.md` (the venue PC and the
mirror), `2026-11-29-venue-build-and-update-design.md` (how the venue PC is
built and updated), and a planned kiosk app for the onn streaming sticks,
which depends on this design.

## Why

Room displays are onn Google TV sticks. Today every replay display records the
video itself. It opens its own WebRTC stream from the camera and keeps raw
frames in a rolling buffer (`website/js/circular-frame-buffer.js`, about 37 MB
per second at 640×480 and 30 fps). The sticks are too weak for this. On top of
that, the 30 fps Logitech C920 makes choppy slow motion.

The camera exists for two things only:
1. **Slow-motion replay** of each heat on the room displays.
2. **An archive** so families can rewatch heats later.

## Goals

- After each heat, every replay display shows a smooth slow-motion replay of
  the finish, starting within a couple of seconds of the result. How soon is
  "soon enough" is still to be judged in a real room. The architecture below
  allows about 1–2 s.
- Recording happens on **one machine at the finish line** (the venue PC in
  our setup), never on the displays. Displays only play finished clips.
- Every clip is saved, labelled by round and heat, so the archive can be shared
  with families after the event.
- **An add-on to standard DerbyNet (decided 2026-12-05).** The recorder ships
  as its own optional package. Without it, DerbyNet behaves exactly as today,
  including the browser replay (`replay.php` with `camera.php`). This keeps the
  route to upstream open.

## Race day and priorities (decided 2026-12-05)

The next race is **2027-01-30**, about 8 weeks out. The camera's return window
closes the next day, 2027-01-31, so problems with it have to show up well
before then.

- **Must-have for race day:** slow-motion replays on the room displays. That
  covers:
  - the onn playback test
  - the recorder
  - the add-on's WebSocket service and nginx forwarding
  - `PLAY_CLIP`
  - clip serving (`video.php`)
  - clip mode in `replay.php`
  - recorder status for the coordinator
  - the free-space check, because it protects the disk that holds the race
    database
  - the camera setup page (Claude's call: it's how the camera gets aimed,
    focused and exposed under the LED panel at the venue; the control script is
    only the fallback)
- **Target, but optional:** the archive, meaning the `ReplayClips` table and
  linking clips to rounds and heats. The user expects it to fit in the 8
  weeks. Build it after the must-haves work end to end. If it slips, clips are
  still saved with their heat names and can be sorted out after the event.
- **Target, after the USB must-haves:** the RTSP/IP camera source (upstream
  issue #303). It isn't needed on race day, because the race uses the ELP.
- **Later:** a recorder on a separate machine.

## Non-goals

- Clips on the cloud mirror (decided 2026-11-28: keep them off for now). The
  archive is shared after the event instead, for example as a shared folder
  link.
- A live camera feed on displays between heats.
- More than one camera at a time.
- Editing or trimming clips by hand.
- 1080p recording. The venue PC can't encode it live (see Hardware test).
- Finding IP cameras on the network automatically (ONVIF). The RTSP address
  is typed in.
- Setting an IP camera's own exposure or mode. That's done in the camera's own
  web page.

## Anti-goals

- A recorder problem delays results or holds up racing. Replay is a nice-to-have,
  and a missing replay is better than a stuck heat.
- Displays start buffering or decoding a live stream again.
- Installing the add-on changes how a standard install behaves for anyone who
  doesn't turn the recorder on.

## How replay works today (from the code)

- **Commands:** the timer reports to `action.timer-message.inc`. The server
  sends replay commands through `inc/replay.inc` (`send_replay_message`):
  `START`, `RACE_STARTS`, `REPLAY`, `CANCEL`, `TEST`, with arguments
  `[skipback ms] [showings] [rate %]`. `START` is sent from `autoadvance.inc`
  with the next heat's name (`<class>_Round<n>_Heat<nn>`).
- **Delivery:** commands go to the WebSocket server if one is configured.
  Otherwise they go to a `replay_queue` file under the home directory (or a
  RaceInfo row), which `replay.php` polls 4 times a second
  (`replay.message`). Each poll empties the queue (`drain_queue`), so without
  WebSocket only one replay display works.
- **The server treats replay as one connected client:** `replay_state`,
  `replay_last_contact` (10 s timeout), `replay_reported`, `replay_trouble`.
  The `replay.message` poll is also the heartbeat.
- **Camera:** `camera.php` (a browser page) or the unmerged `headless-camera`
  branch (Python, aiortc) streams live WebRTC video to each display. Setting
  up the connection goes through the WebSocket server or a database mailbox
  (`message.send` / `message.retrieve`).
- **Display:** `replay.php` wraps a normal kiosk page in an iframe
  (`#interior`, carrying the kiosk's `address`), so the coordinator still
  assigns what that screen shows. On a replay it lays the replay full-screen
  over the kiosk page, posts `replay-started` to the interior page, then hides
  the replay and posts `replay-ended`.
- **Archive:** `action.video.upload.inc` saves uploaded recordings into
  `video-directory` under the uploaded filename. The `roundid` it receives is
  ignored, so nothing links clips to heats. It has **no permission check**
  (`TODO Protect against unauthorized uploads`). **Nothing serves files from
  `video-directory` back to browsers.** It's write-only today.
- **The WebSocket server** (`extras/websocket/ws-server.js`) is an optional
  extra, described in its commit as "an example websocket server". No
  installer sets it up. It's turned on by two hidden RaceInfo settings that
  have no settings-page UI:
  - `_websocket_url`: the full `ws://` URL that pages connect to.
  - `_ws_trigger_port`: `port:ipaddr`, where PHP hands messages to the server
    over raw TCP.

  It groups clients by URL path, so one server can serve several DerbyNet
  sites. It has no authentication. Today it carries only replay commands and
  the WebRTC connection setup.
- **Unmerged branches:**
  - `replay-dynamic-skipback`: sets the skipback from the actual race time
    (excluding DNFs), with configurable post-trigger recording, and adds
    coordinator settings for duration, showings and speed. It conflicts with
    current master in one hunk of `action.timer-message.inc`.
  - `compressed-chunk-buffer`: lowers display memory use.

## Hardware

- **Camera (arrived 2026-12-05):** ELP-U3GS0234C-TIB2812. Color AR0234 global
  shutter, UVC, 2.8–12 mm varifocal CS lens with locking set screws. USB id
  `32e4:5234`. Stable device path
  `/dev/v4l/by-id/usb-Global_Shutter_Camera_Global_Shutter_Camera_2605160001-video-index0`.
  - Formats: MJPEG and YUYV. MJPEG 1280×720 up to 200 fps and 1920×1080/1200
    up to 120 fps.
  - **Mode: 1280×720 MJPEG at 120 fps** (measured: a true 120.0 fps).
  - **Its MJPEG frames are 4:2:2**, which matters for hardware encoding (see
    Hardware test).
  - **It defaults to 50 Hz power-line frequency, and that resets whenever it's
    unplugged.** The recorder must set 60 Hz (`power_line_frequency=2`) every
    time it opens the camera.
  - Return window ends 2027-01-31.
  - The cable is 1.5 m. A longer run needs an active USB 3 extension.
  - It needs a 1/4" tripod clamp or arm above the finish.
- **Light:** a flicker-free, diffused, daylight (about 5600K), dimmable LED
  video panel above and slightly in front of the finish, angled down. **It's
  essential, not optional.** At a fixed 8 ms exposure, ordinary indoor light
  gave a nearly black picture. A short exposure that freezes fast cars needs
  much more light.
- **Venue PC:** Dell Inspiron 3050, Celeron J1800 (2 cores, Bay Trail), 1.8 GB
  RAM, Debian 13, headless at the finish line on battery. It runs DerbyNet
  (nginx + PHP-FPM + SQLite), `derby-timer.jar`, and the mirror agent. Its Intel
  GPU has VAAPI JPEG decode and H.264 encode (i965 driver).
- The C920 (30 fps) stays as a development and backup camera.

## Hardware test (2026-12-05, throwaway, on the venue PC)

| Test | Result |
|---|---|
| Camera's own rate, 720p MJPEG (`v4l2-ctl --stream-mmap`) | 120.0 fps |
| ffmpeg capture of the same | 120 fps after a ~1.4 s startup gap, no later drops |
| MJPEG data rate | 720p: ~8 MB/s (20 s ≈ 160 MB). 1080p: ~16.7 MB/s |
| Encode 8 s of 720p120 after the heat, libx264 ultrafast | 18 s (both cores) |
| Same, libx264 veryfast | 33 s |
| Same, VAAPI | 8.7 s |
| **Live 720p120 → VAAPI H.264, continuously** | **keeps up with every frame, ~45–50% of one core** |
| VAAPI encoder ceiling at 720p (file input) | ~147 fps |
| Live 1080p120 → VAAPI | ~52 fps, can't keep up |
| JPEG decode of 8 s: VAAPI vs CPU | 1.4 s vs 7.6 s |

The working ffmpeg pipeline:

```
ffmpeg -hwaccel vaapi -hwaccel_output_format vaapi \
  -f v4l2 -input_format mjpeg -video_size 1280x720 -framerate 120 -i <device> \
  -vf scale_vaapi=format=nv12 -c:v h264_vaapi -profile:v main -b:v 12M -g 60 ...
```

Without `scale_vaapi=format=nv12`, the encoder fails with "No usable encoding
profile found", because the decoded frames are 4:2:2.

**Conclusion:** encoding after the heat can't meet the goal on this PC, even
with the hardware encoder. Encoding continuously can. The RAM upgrade isn't
needed (about 1.3 GB stayed free).

## Approaches considered

**Where recording happens:**
- **A. A dedicated recorder service at the finish line (chosen 2026-11-28).**
  It's built on ffmpeg, holds a rolling buffer, cuts an MP4 per heat, and the
  displays play the file.
- **B. Run the browser recorder on the venue PC** (a hidden browser on
  `replay.php`). Rejected: browser capture at 120 fps is fragile and gives
  little control over frame rate and exposure.
- **C. Keep recording on the displays** with the compressed chunk buffer.
  Rejected, because the sticks are the bottleneck.

**How the recorder buffers (settled by the hardware test, 2026-12-05):**
- **Encode continuously (chosen).** The hardware encoder turns the live feed
  into H.264 all the time. A clip is a stream copy of the last few seconds,
  ready within about 1 s of the cut.
- **Buffer raw MJPEG and encode after the heat (the v1 design).** Rejected:
  8.7–18 s per 8 s clip on this PC.

**How commands reach the recorder and all displays (decided 2026-12-05):**
- **The add-on brings the WebSocket server (chosen).** The server already
  prefers WebSocket, so this is the smallest server change, and upstream
  already treats WebSocket as an optional extra.
- **Make the queue-file fallback deliver to every listener.** It would also
  fix multiple browser replay displays for everyone. Not chosen for now. It
  would be a bigger server change, and it may be worth offering upstream
  separately.

## Design

### Packaging: the add-on

A separate package (for example `derbynet-replay-recorder`) next to
`derbynet-server`, from the fork's `extras/replay-recorder/`. It installs:

- **The recorder service:** systemd, with its own system user in the `video`
  and `render` groups.
- **The WebSocket service:** `extras/websocket/ws-server.js` under Debian's
  `nodejs` and `node-ws`, listening only on localhost (8010 for browsers via
  nginx, 8020 for PHP).
- **An nginx snippet** (`/etc/nginx/derbynet/replay-websocket.snippet`,
  included before `location / {` in `sites-available/default`) that forwards
  a WebSocket path (`/derbynet/ws`) to port 8010, so pages loaded over http
  or https can reach it. nginx needs no extra modules.
- **A control script** in the style of the `headless-camera` branch's
  `camera-ctl`: start, stop, status, a test clip, and camera settings.
- **A config file** (for example `/etc/derbynet-replay.conf`) holding only the
  server URL and the Timer role credentials, as `/etc/derbynet.conf` holds them
  for `derby-timer.jar`.
- **A camera settings file** owned by the recorder (for example
  `/var/lib/derbynet-replay/camera.json`). It holds:
  - the chosen source: USB device by its stable `by-id` path, or an RTSP
    address with login, transport and latency
  - mode
  - exposure, gain, white balance and mains frequency
  - buffer length

  The setup page edits it (below). The settings belong to the installation,
  not to an event, so switching event databases keeps the camera setup.

Both services run at lower CPU and IO priority than nginx and the timer.
**Same machine first (Claude's call, 2026-12-05):** the first build supports
the recorder only on the DerbyNet server machine, which is our setup. That lets
it write clips straight into `video-directory` and write its settings straight
into the event database, as the mirror agent does. A separate recorder machine
isn't ruled out, but it would need two more pieces that aren't in this build:
- an HTTP upload for clips (~12 MB each, so PHP upload limits matter)
- a server action for the settings below, which must not let a Timer login
  choose the host and port PHP connects to

**Turning it on:** when the recorder starts, and each time it notices the
active event database change, it writes `_websocket_url` and `_ws_trigger_port`
directly into that event's RaceInfo, the same way the mirror agent writes
`mirror-public-url`. It finds the active database through
`local/config-database.inc`, as `derbynet-snapshot` does. Switching to a new event database therefore
needs no setup step. Removing the add-on, or turning off the recorder with
`--disable`, clears them, so `replay.php` goes back to polling. While they're
set, the WebSocket service also speeds up browser replay displays, which
already know how to use it.

**Same-origin WebSocket URL (small server and ws-server change):** today
`_websocket_url` must be a full `ws://host:port/...` URL. Displays may reach the
server by IP or by name, over http or https, so one fixed URL doesn't fit all of
them. The changes:
- If `_websocket_url` is a path (it starts with `/`), `message-poller.js` builds
  the URL from the page's own location (http→ws, https→wss, same host). Full
  URLs keep working as today.
- `ws-server.js` routes PHP's messages with `new URL(json.url).pathname`, which
  throws an error for a bare path in Node. It must accept a path as well, for
  example by resolving it against a dummy base.
- Browsers register under the path they connect with. nginx must forward the
  WebSocket path unchanged (`ProxyPass /derbynet/ws ws://127.0.0.1:8010/derbynet/ws`),
  so it matches the path PHP sends.

### Recorder service

- **Capture and encode:** one long-running ffmpeg process does the live
  pipeline from the hardware test: V4L2 MJPEG 1280×720 at 120 fps → VAAPI
  decode → `scale_vaapi=format=nv12` → `h264_vaapi`, Main profile, about
  12 Mbit/s. It uses a keyframe every 30 frames (0.25 s), so a cut never
  starts more than 0.25 s early. It uses **one B-frame** (`-bf 1`), so every
  other frame is one that no other frame depends on. That is what makes the
  60 fps copy (step 6 below) a stream copy.
- **Camera settings at every start:**
  - 60 Hz power-line frequency.
  - Manual exposure at a configured value. Aim for 1–2 ms with the LED panel;
    never longer than 1/120 s (`exposure_time_absolute` is in 100 µs units).
  - Fixed gain and white balance from config, so the picture doesn't drift
    between heats.

  The setup page (below) shows a live preview to help set exposure and focus.
  The control script can save a still frame as a fallback.
- **Rolling buffer (Claude's call):** ffmpeg's segment muxer writes 1 s
  MPEG-TS segments into tmpfs (`/dev/shm` or a private tmpfs), with the start
  time of each segment recorded against the recorder's clock. It keeps about
  20–30 segments and deletes older ones. That's about 1.5 MB/s at 12 Mbit/s,
  so 30 MB for 20 s. Nothing is decoded again to make a clip.
- **On `START <name>`:** remember the heat name for labelling.
- **On `RACE_STARTS`:** note the time. This is the gate opening, and it's the
  preferred anchor for the cut.
- **On `REPLAY [skipback] [showings] [rate]`:**
  1. Wait for the post-trigger window. That's the coordinator setting
     `replay-record-after` from the skipback branch (RaceInfo, default 1000 ms).
     The config file's value is only a default for when the setting is missing.
  2. Choose the window, then pick the segments covering it:
     - If a `RACE_STARTS` came for this heat: from the gate opening minus a
       short pre-roll (about 0.5 s) to the end.
     - Otherwise: from `REPLAY` receipt minus skipback to the end.

     The gate anchor matters because `FINISHED` can arrive late (for example a
     DNF lane waiting out the timer's timeout), and the skipback branch's
     "entire race" skipback is measured from `REPLAY`. A late `REPLAY` would
     otherwise push the start of the race out of the clip.
  3. Cap the clip at the buffer length.
  4. Join the segments with a stream copy (concat), trimmed at the first
     keyframe at or before the start.
  5. Write a normal-speed MP4 with `+faststart` to `video-directory`. It's
     ready about 1 s after the cut.
  6. **Write a 60 fps copy** next to it (`<name>_60fps.mp4`) by dropping the
     B-frames without re-encoding:
     `ffmpeg -i <clip> -map 0:v -c copy -bsf:v filter_units=discard=nonref -movflags +faststart <copy>`.
     With `-bf 1` these are every other frame, except that each closed
     30-frame GOP ends on a P, so 16 of 30 are kept (~59 fps from the ELP's
     ~110). The drop goes by frame type, not by time, because the recording
     keeps the camera's own uneven frame times (`-fps_mode passthrough`; a
     constant-rate output padded with duplicates and kept only ~33 real fps).
     The first version dropped by timestamp parity on a 120 fps grid, which
     only worked with the padded constant rate. The timestamp-parity version
     took 0.36 s for a 10 s clip on the venue PC. On 2026-12-09, real
     h264_vaapi segments on the venue PC (ffmpeg 7.1.6) lost exactly their 168
     B-frames, and all 192 kept frames decoded identical to the full clip. The displays play this copy at 0.5x
     (see "Displays"). Both are announced together.

  All times are on the recorder's own clock, measured from when each command
  arrives, so nothing has to sync clocks.
  - **The timer:** last year's timer was "The Champ" (eTekGadget SmartLine). Its
    DerbyNet profile polls the start switch (`rs`) and reports `GATE_OPEN`,
    which reaches the recorder as `RACE_STARTS`, when the start switch is wired
    up.
- **Clip announcement:** it posts the new clip to the server (heat name, file,
  frame rate, duration, the `REPLAY` it answers). The server then sends
  `PLAY_CLIP` to the displays.
- **`CANCEL`:** drop any pending cut.
- **Status:** it plays the role of the "connected replay client". It sends the
  heartbeat and status (`replay_last_contact`, `replay_reported`,
  `replay_trouble`), so the coordinator sees whether replay is healthy.
  - **The recorder is the only replay status source (Claude's call).** In clip
    mode `replay.php` doesn't call `replay.message`. Today every display does,
    every 5 s even with WebSocket, and each call overwrites the status, which
    would hide recorder trouble.
  - **Display health** is already visible on the kiosk dashboard, because the
    interior kiosk page reports in as usual.
  - **Trouble must not stop the recorder's commands.** Today a `TROUBLE` state
    makes `send_replay_message` drop commands. With the recorder, trouble is
    shown to the coordinator, but commands keep flowing over WebSocket so the
    recorder can recover by itself. Nothing sets `TROUBLE` today, so this
    defines it fresh.
  Trouble covers:
  - camera missing
  - ffmpeg restarting
  - frame rate below about 100 fps (the camera's real frame rate, without
    ffmpeg's duplicates; the ELP delivers about 110 fps, so a 110 threshold
    would flap)
  - a failed cut
- **Failure:** if the camera disappears or ffmpeg dies, the recorder restarts
  it (with backoff), reports trouble, and skips any replay it can't cut. It
  never blocks the timer or the server.
- **RTSP/IP camera source (upstream issue #303, "IP Cam replay camera", open
  since 2024-01):** IP cameras already send H.264, so the recorder copies the
  stream into the same segment buffer with no encoding. That's the lightest
  source on the J1800. Cuts, clips, `PLAY_CLIP` and the archive are identical.
  - **Transport:** TCP by default (`-rtsp_transport tcp`), which is more
    reliable on Wi-Fi. UDP is an option.
  - **Latency:** a per-source `latency_ms` shifts the cut window to make up for
    the stream delay. It's 0 for USB. The preview helps set it: wave at the
    camera and see how late the wave shows.
  - **Dropouts:** the recorder reconnects with backoff and reports trouble,
    the same as a missing USB camera.
  - **Frame rate:** most IP cameras run at 25–30 fps, so their slow motion is
    choppier than the ELP's. The docs should say so.
  - **Testing without an IP camera:** MediaMTX serving a recorded clip, plus a
    phone RTSP camera app. A real PoE camera test is worthwhile before
    offering this upstream.
- **C920 (development):** the same pipeline at 1280×720, 30 fps, MJPEG.

### Camera setup page (decided 2026-12-05)

Used while setting up the camera before the race. It's for the Race
Coordinator role.

```
Replay camera                                   ● Recording  120.0 fps  disk 18 GB free
┌──────────────────────────────┐  Camera   [ELP Global Shutter (USB) ▾]  ↻ rescan
│                              │           ( ) RTSP: [rtsp://...         ] latency [ 0] ms
│      live preview            │  Mode     [1280×720 @ 120 fps ▾]
│      (~5 fps, for aiming     │  Exposure [====|-----] 1.5 ms   Gain [==|---]
│       and focus)             │  White bal. [auto ▾]   Mains [60 Hz ▾]
└──────────────────────────────┘  [Test replay]  [Save]
```

- **Camera choice:** a list of the USB cameras the recorder found, with a
  rescan button, or an RTSP address (with login, transport and latency).
- **Mode list:** built from the chosen camera's own formats (`v4l2-ctl
  --list-formats-ext`), not a fixed list.
- **Camera controls:** exposure, gain, white balance and mains frequency, for
  USB only. The ranges come from the camera's own controls. They apply
  immediately, so the effect shows in the preview. For RTSP these are set in
  the camera's web page.
- **Status line:** recording state, actual frame rate, free disk space, and any
  trouble.
- **Test replay:** sends DerbyNet's existing `TEST` command. The recorder cuts
  the last few seconds and the replay displays play it as a `PLAY_CLIP`.
- **Save** writes the settings to the recorder's camera settings file, so they
  survive restarts. Unsaved changes still apply live, for trying things.

**How it works (Claude's calls):**
- **The preview comes from the recorder.** Only one program can open a USB
  camera, so the page can't open it itself.
  - **USB:** the recorder already gets JPEG frames from the camera. A second
    ffmpeg output, after the recording output, stream-copies about 5 fps to a
    tmpfs file: every Nth camera JPEG (N = fps/5, 24 at 120 fps, the rest
    dropped by the `noise` bitstream filter), written atomically
    (`preview.jpg`, so the page never reads half a JPEG), with no extra
    encoding. Writing every camera frame throttled the whole pipeline on the
    venue PC to about half real time.
  - **RTSP (and the test source):** it decodes and encodes a JPEG at 5 fps
    (for RTSP, VAAPI H.264 decode).
  - **Serving it:** for USB the preview output is always on (a stream copy
    with no measurable CPU), because switching it would restart ffmpeg and
    empty the replay buffer whenever the setup page opens or closes. A decoded
    preview (RTSP, test source) runs only while the setup page is open: the
    page asks for it, and it stops on its own after about a minute with no
    requests. A small PHP page serves the latest frame, and the setup page
    reloads it. Same machine only, like the rest of the first build.
- **Settings go through the server, never straight over the WebSocket.** The
  WebSocket server has no login, so anyone on the Wi-Fi could otherwise change
  the camera. The flow:
  1. The page posts changes to a new DerbyNet action that requires the Race
     Coordinator role.
  2. The server passes them to the recorder as a command on a recorder-only
     topic through `_ws_trigger_port`. That's PHP to localhost, which a Wi-Fi
     client can't reach.
  3. The recorder applies them, and reports back its current settings, the
     camera list and the formats of the selected camera, through its own
     Timer-role action. The server keeps that report (for example in RaceInfo
     as JSON) for the page to show.

  The recorder must ignore settings commands that arrive any other way, for
  example from a browser connected to the WebSocket.
- **Applying changes:**
  - **Exposure, gain, white balance and mains:** set immediately with
    `v4l2-ctl`, with no restart.
  - **Camera, mode or RTSP address:** restart the capture. That takes about
    2 s, including ffmpeg's startup gap. The buffer starts empty, which is
    fine before a race.

### Server changes (small, backward compatible)

- **New action, clip announcement**, requiring the Timer role (the recorder
  logs in like `derby-timer.jar`). It records the clip and sends
  `PLAY_CLIP <url> <showings> <rate>` with `send_replay_message`. The server
  picks the copy for the configured rate: the 120 fps clip at 25 % or below,
  otherwise the 60 fps copy, so the stick shows at most about 30 frames per
  second (see "Displays").
  `video.upload` is left as it is, so browser replay uploads keep working.
- **New table, `ReplayClips`:**
  - clip id
  - round id
  - heat
  - file name
  - time
  - frame rate
  - duration
  - linked flag

  The server records which round and heat just finished when it sends
  `REPLAY`, and the announcement is matched to it. Every clip is kept. If a
  heat is rerun, the **newest clip** is linked to the heat, and older ones
  stay in the archive unlinked. Heats the timer reported as all zeros still
  get a clip, but it's marked as such and not linked.
- **New setup page and its actions** (above): the page itself, a
  coordinator-only "change recorder settings" action, a Timer-role "recorder
  report" action, and the preview image page.
- **New page that serves clips**, for example `video.php/<clip id>`, like
  `photo.php` does for photos. It needs HTTP Range support, because `<video>`
  uses range requests to seek and replay. Displays and the coordinator need
  to read clips, so it needs no special role.
- **`_websocket_url` as a path** (above).
- **Replay status from the recorder:** the existing `replay_*` RaceInfo keys,
  updated by the recorder's heartbeat. There's one replay status source per
  event: with the recorder running, browser recording displays shouldn't run.
- **Base branch:** `master` plus the `replay-dynamic-skipback` work rebased
  onto it (one conflicting hunk in `action.timer-message.inc`). The recorder
  uses its skipback and coordinator settings. `headless-camera` and
  `compressed-chunk-buffer` aren't prerequisites.
- When no recorder is running, the server behaves exactly as today.

### Displays (decided: keep today's `replay.php` behaviour)

- `replay.php` gets a clip mode. In it, it opens no camera stream and keeps no
  frame buffer. On `PLAY_CLIP` it shows a full-window `<video>` over the
  interior kiosk page and plays the MP4 `showings` times at `playbackRate` =
  the configured rate. Then it hides the video. The same `replay-started` /
  `replay-ended` messages go to the interior page.
- Clip mode is chosen when the recorder is the replay source. For example,
  the recorder's connection sets a RaceInfo flag that `replay.php` reads, or a
  URL parameter. **Left to the builder.**
- Browser replay displays ignore `PLAY_CLIP`. Clip-mode displays ignore
  `REPLAY` (they don't record).
- Displays that should show replays open `replay.php` (with their kiosk
  `address`) instead of `kiosk.php`. Others use `kiosk.php` as usual.
- Slow motion is applied at playback, so one clip (plus its 60 fps copy)
  serves every display and the archive.
- **onn sticks show about 30 frames per second at most** in a browser (tested
  2026-12-06, below). So the 120 fps clip plays at 0.25x (30 on screen) and the
  60 fps copy at 0.5x (also 30 on screen). Last year's 0.5x with a 30 fps
  camera showed 15.
- The planned onn kiosk app opens `replay.php` like a browser would. Native
  clip playback is the app's own design decision.

### Archive

- Clips stay in `video-directory`, labelled by round and heat (and recorded in
  `ReplayClips`). At 12 Mbit/s an 8 s clip is about 12 MB, so a whole race
  is well under 1 GB per hundred heats. Even a few hundred clips with reruns
  is about 3–4 GB. The venue PC has about 20 GB
  free. **The recorder checks free space** and reports trouble below a
  threshold, rather than filling the disk that holds the race database.
- After the event, the archive is shared with families outside DerbyNet (for
  example as a shared folder link). Putting clips on the mirror is deferred. If
  that's done later, it needs a privacy decision (a family code, or public).

## Known limitations

- **The WebSocket server has no authentication.** Anything on the `DerbyNet`
  Wi-Fi could send replay commands, for example making displays play a clip
  early or show the wrong one. It can't change results. The Wi-Fi password
  covers this for now.
- **ffmpeg takes ~1.4 s to start capturing.** That only matters when the
  recorder (re)starts, not per heat.
- **720p only on this PC.** 1080p needs faster hardware.
- **0.75x and 1x replays stutter on onn sticks** in a browser, since even the
  60 fps copy needs more than about 30 frames per second on screen. A 30 fps
  copy made the same way (three B-frames) broke frames at keyframe boundaries
  in testing, so it isn't used. Use 0.5x or 0.25x.

## Calls made by Claude (not discussed with the user)

- Slow motion is applied at playback (`playbackRate`), not baked into the file.
  One normal-speed clip serves the room and the archive.
- A new `PLAY_CLIP` command rather than changing `REPLAY`, so existing browser
  replay is untouched.
- The buffer is 1 s MPEG-TS segments in tmpfs, and clips are cut by stream
  copy.
- A keyframe every 0.25 s and about 12 Mbit/s. These are starting values, to
  tune against picture quality and clip size.
- The recorder writes `_websocket_url` and `_ws_trigger_port` itself, and
  `_websocket_url` becomes a same-origin path.
- nginx forwards the WebSocket path, so no extra port is exposed.
- A new `video.php` for serving clips, with HTTP Range support.
- A free-space check on the clip directory.
- The first build is same-machine only, and writes settings straight into the
  database.
- Cuts are anchored on `RACE_STARTS` when it arrives, and `REPLAY` receipt is
  the fallback. The coordinator's `replay-record-after` wins over the config
  file.
- The recorder is the only replay status source. Clip-mode displays stop
  polling `replay.message`, and trouble no longer drops commands.
- The setup page is a race-day must-have.
- The preview comes from the recorder as tmpfs JPEGs (camera JPEG passthrough
  for USB), only while the page is open.
- Settings changes go page → coordinator action → server → recorder, never
  straight over the WebSocket.
- Camera settings live in a recorder-owned file, not in the event database.
- RTSP is tested with MediaMTX and a phone app.
- The 60 fps copy is named `<name>_60fps.mp4`, kept alongside the clip in the
  archive, and chosen by the server from `replay-rate` (above 25 → the copy).

## Left to the builder

- The recorder's language. Python fits the `headless-camera` tooling and
  systemd well.
- How the recorder receives commands: a WebSocket client on the
  `replay-commands` topic is the natural fit.
- The exact clip-announcement action name and payload, and the clip naming
  scheme.
- How `replay.php` decides it's in clip mode.
- Packaging details: one package with two services that can each be turned
  on, or two packages.

## Still to verify with hardware

- **Done 2026-12-06: onn stick playback** (kiosk #1, "onn. Full HD Streaming
  Device", Android 14, 59.94 Hz, its preinstalled browser, measured over ADB
  with `requestVideoFrameCallback` and `getVideoPlaybackQuality`):

  | Clip | Speed | Shown fps | Dropped |
  |---|---|---|---|
  | 120 fps (test pattern or camera) | 25 % | 30.0 | 0 % |
  | 120 fps test pattern | 50 % | ~39 | 24–32 % |
  | 120 fps camera clip (full or tv range) | 50 % | ~37 | 41–44 % |
  | 120 fps at 480p | 50 % | 46 | 17 % |
  | 60 fps copy | 100 % | 37 | 36 % |
  | **60 fps copy (B-frames dropped)** | **50 %** | **30.0** | **0 %** |

  The stick tops out around 30–40 frames per second on screen, even for
  ordinary 60 fps video, whatever the decode load. The user chose the 60 fps
  copy (Recorder service, step 6) over replaying only at 0.25x. A native
  player in the planned kiosk app may do better; test it when the app exists.
  Only one stick was tested, with still and synthetic footage.
- **Done 2026-12-09: passthrough recording and the B-frame copy on the venue
  PC** (derbynet-replay 11.0-1943+kezar.9ee1702, the camera plugged in since
  12-06). The buffer kept every camera frame: 119 of 119 frame gaps in a
  segment were 8.3 ms, and the recorder reported 119.8 fps (the 12-06
  constant-rate recording kept ~33). ffmpeg used ~42 % of one core. A `TEST`
  clip of 5.38 s had 625 frames. Its copy had 333 frames (~62 fps), exactly
  the clip minus its 292 B-frames, in order and bit-identical. It was
  announced about 1 s after the `TEST`. Played on kiosk #1 the same way as on 12-06:

  | Clip | Speed | Shown fps | Dropped |
  |---|---|---|---|
  | **60 fps copy (B-frames dropped)** | **50 %** | **30.2–30.7** | **~2 %** |
  | full clip | 25 % | 27–29.5 | ~5 % |
  | full clip | 50 % | 34–36 | ~39 % |

  The copy still plays at the stick's ~30 fps. The few drops are probably
  the one place per GOP where two kept frames are 8 ms apart (the GOP's last
  P). The full clip at 25 % now drops ~5 %, against 0 % for the 12-06
  constant-rate clip.
- **Done 2026-12-09: where the remaining frames are lost.** A 70 s recorder
  run kept ~116 fps. On its timeline, 17 ms gaps (a missing slot) mix with
  0 ms gaps (two frames in one slot). The pairs come from frame times being
  rounded to a 1/120 s grid, so the camera's ±4 ms jitter pushes frames into
  neighbouring slots. Only the net shortfall (~3 %) is real loss. Variants
  ran on the venue PC for 20 s each, with the recorder off and the buffer in
  /dev/shm. Real fps comes from `-progress`; with passthrough there are no
  duplicates:

  | Variant | Real fps |
  |---|---|
  | raw MJPEG copy (no decode or encode) | 120.3 |
  | VAAPI decode + `scale_vaapi`, no encode | 120.2 |
  | recorder pipeline, preview output off | 118.3–118.7 |
  | **recorder pipeline as shipped (with preview copy)** | **115.5–117.3** |
  | as shipped, `-thread_queue_size 4096` | 117.1–117.8 |

  The camera, USB and JPEG decode lose nothing. Encoding costs ~1.5 fps,
  with ~26 % iowait (likely GPU waits). The always-on preview copy costs
  ~1.5 fps more. A bigger input queue doesn't help. The recorder's Python
  only supervises ffmpeg (~1 % CPU); all per-frame work is in ffmpeg and
  VAAPI, so rewriting the recorder in another language wouldn't change
  this. Accepted as is: ~117 fps, one frame in ~40 missing (8 ms each),
  well above the 100 fps trouble threshold. If more is ever needed, making
  the USB preview on-demand (like the test and RTSP sources) wins back
  ~1.5 fps, at the cost of an ffmpeg restart when the setup page opens.
- Exposure and light: the shortest exposure that gives a usable picture under
  the LED panel at the finish line, and whether cars look sharp at that
  exposure.
- Load during a real race: recorder + nginx + timer + mirror agent together
  on the J1800, while displays fetch clips.
