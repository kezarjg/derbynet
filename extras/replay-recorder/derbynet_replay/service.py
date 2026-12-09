"""The recorder service: one asyncio loop that

- supervises the capture ffmpeg (restart with backoff), filling the segment
  buffer, and tracks its frame rate;
- listens on the WebSocket server for replay commands and (trusted) settings;
- cuts a clip per heat plus its 60 fps copy and announces it to DerbyNet;
- reports status to DerbyNet every 2 s;
- follows event-database switches, writing its RaceInfo keys into each event;
- checks free space in the clip directory.

Blocking work (cuts, HTTP, php, v4l2-ctl) runs in threads, so WebSocket
handling and the report never stall.  All times are on the monotonic clock."""
import argparse
import asyncio
import collections
import ctypes
import datetime
import json
import logging
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

from . import buffer, camera, config, cutter, pipeline, raceinfo_client, server

log = logging.getLogger("derbynet-replay")

CMD_TOPIC = "replay-commands"
CONTROL_TOPIC = "replay-recorder-control"
SUBSCRIBER = "replay-recorder"

SCAN_INTERVAL = 0.25
REPORT_INTERVAL = 2.0
EVENT_INTERVAL = 5.0
LOW_DISK_BYTES = 2 * 1024 ** 3
LOW_FPS = 100            # at 120 fps; scaled for other modes.  The ELP's real
                         # rate is about 110, so 110 would flap.
LOW_FPS_SECONDS = 10
PROGRESS_STALE = 3.0     # no ffmpeg progress for this long counts as 0 fps
FPS_WINDOW = 5.0         # seconds of video the frame rate is measured over
FPS_MIN_SPAN = 1.0       # no rate until this much video has been seen
CLOSE_WAIT = 3.0         # longest wait past the window end for its segment to close
CUT_FAILED_SECONDS = 30  # how long a failed cut stays reported
BACKOFF_MAX = 30
STALL_SECONDS = 5        # no new segment for this long (or since start) = stalled
KILL_WAIT = 2            # seconds between terminate and kill
NICENESS = 5
DEFAULT_RECORD_AFTER_MS = 1000
DEFAULT_SKIPBACK_MS = 4000

RESTART_KEYS = {"source", "width", "height", "fps", "encoder", "buffer_seconds"}
PREVIEW_SECONDS = 60       # keep the preview running this long after the last request
CONTROL_KEYS = {"exposure", "gain", "white_balance", "mains_hz"}


def sanitize_heat(name) -> str:
    """A heat name from START, reduced to [A-Za-z0-9_-] (spaces become _), at
    most 60 characters; 'heat' if nothing is left."""
    s = re.sub(r"[^A-Za-z0-9_-]", "", str(name or "").replace(" ", "_"))[:60]
    return s or "heat"


def clip_name(heat, test=False, when=None) -> str:
    stamp = (when or datetime.datetime.now()).strftime("%Y%m%d-%H%M%S")
    return "%s_%s.mp4" % ("test" if test else sanitize_heat(heat), stamp)


class Backoff:
    """Restart delays 1, 2, 4 ... capped at 30 s."""

    def __init__(self, cap=BACKOFF_MAX):
        self.cap = cap
        self.delay = 1

    def next(self) -> int:
        d = self.delay
        self.delay = min(self.delay * 2, self.cap)
        return min(d, self.cap)

    def reset(self) -> None:
        self.delay = 1


class FpsMeter:
    """The camera's real frame rate, from ffmpeg's -progress blocks.

    - Real frames only: the output runs at a constant 120 fps, and ffmpeg
      duplicates frames to fill in when the camera delivers fewer, so the
      count is the input frames, frame - dup_frames + drop_frames.
    - Timed by the video, not by arrival: the blocks can arrive in bursts
      (seen with VAAPI on the venue PC), so the rate is frames per second of
      out_time over the last FPS_WINDOW seconds of video.
    - Which output the numbers describe: ffmpeg's -progress frame=,
      dup_frames= and drop_frames= are those of the FIRST output, so
      pipeline.ffmpeg_args always puts the recording (segment) output first
      and the preview, when on, second.  The recording runs at the mode's
      constant rate, duplicating frames when the camera delivers fewer, hence
      frame - dup + drop.  Checked against real ffmpeg with each kind of
      preview present.
    - Arrival time only tells whether ffmpeg is still making progress: no
      advance of out_time for PROGRESS_STALE seconds counts as 0 fps (ffmpeg
      7+ keeps printing -progress blocks when no frames come in)."""

    def __init__(self):
        self.samples = collections.deque()   # (out_time s, input frames)
        self.last_arrival = None             # when out_time last advanced
        self.low_since = None

    def reset(self):
        self.samples.clear()
        self.last_arrival = None
        self.low_since = None

    def feed(self, block: dict, t: float, threshold: float) -> None:
        """One -progress block (key -> value strings), arrived at time t."""
        try:
            frames = int(block["frame"]) - int(block.get("dup_frames", 0) or 0) \
                + int(block.get("drop_frames", 0) or 0)
            media = int(block["out_time_us"]) / 1e6
        except (KeyError, ValueError):
            return
        if self.samples and media <= self.samples[-1][0]:
            return                           # no new video: not progress
        self.last_arrival = t
        self.samples.append((media, frames))
        while len(self.samples) > 2 and media - self.samples[1][0] >= FPS_WINDOW:
            self.samples.popleft()
        fps = self.fps(t)
        if fps is not None and fps < threshold:
            if self.low_since is None:
                self.low_since = t
        elif fps is not None:
            self.low_since = None

    def fps(self, now: float):
        if self.last_arrival is None:
            return None
        if now - self.last_arrival > PROGRESS_STALE:
            return 0.0
        if len(self.samples) < 2:
            return None
        m0, f0 = self.samples[0]
        m1, f1 = self.samples[-1]
        if m1 - m0 < FPS_MIN_SPAN:
            return None
        return (f1 - f0) / (m1 - m0)

    def low_for(self, now: float) -> float:
        """Seconds the rate has been below threshold (stalled counts too)."""
        if self.last_arrival is not None and now - self.last_arrival > PROGRESS_STALE:
            since = self.low_since if self.low_since is not None else self.last_arrival
            return now - since
        return 0.0 if self.low_since is None else now - self.low_since


def _child_setup():  # runs in the forked child, before exec
    try:
        os.nice(NICENESS)
    except OSError:
        pass
    try:  # die with the recorder (PR_SET_PDEATHSIG)
        ctypes.CDLL("libc.so.6", use_errno=True).prctl(1, signal.SIGTERM)
    except (OSError, AttributeError):
        pass


async def spawn_process(argv):
    return await asyncio.create_subprocess_exec(
        *argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, preexec_fn=_child_setup)


def probe_camera(settings):
    """(cameras, formats, controls) for the report.  Blocking (v4l2-ctl)."""
    cams = [{"id": c["device"], "name": c["name"], "kind": "usb"} for c in camera.list_usb()]
    fmts, ctrls = [], {}
    src = settings.get("source", {})
    dev = src.get("device")
    if src.get("kind", "usb") == "usb" and dev and os.path.exists(dev):
        try:
            fmts = camera.formats(dev)
            ctrls = camera.controls(dev)
        except (OSError, subprocess.SubprocessError) as e:
            log.warning("cannot read camera formats/controls: %s", e)
    return cams, fmts, ctrls


def disk_free(path) -> int:
    return shutil.disk_usage(str(path)).free


def _valid_setting(key, value, default) -> bool:
    if key == "white_balance":
        return value == "auto" or (isinstance(value, int) and not isinstance(value, bool))
    if key == "encoder":
        return value in ("vaapi", "software", "copy")
    if key == "source":
        if not (isinstance(value, dict) and value.get("kind", "usb") in ("usb", "test", "rtsp")
                and all(isinstance(v, (str, int)) for v in value.values())):
            return False
        if value.get("kind") == "rtsp":
            url = value.get("url")
            return isinstance(url, str) and url.startswith("rtsp://") and len(url) > len("rtsp://")
        return True
    if key in ("width", "height", "fps"):
        return isinstance(value, int) and not isinstance(value, bool) and value > 0
    if isinstance(default, int):
        return isinstance(value, int) and not isinstance(value, bool) and value >= 0
    return isinstance(value, type(default))


class _Throttle:
    """Logs a repeating failure at most once a minute."""

    def __init__(self):
        self.last = {}

    def warn(self, key, msg, *args):
        now = time.monotonic()
        if now - self.last.get(key, -1e9) >= 60:
            self.last[key] = now
            log.warning(msg, *args)

    def clear(self, key):
        self.last.pop(key, None)


class Recorder:
    def __init__(self, cfg: config.Config, *, session, raceinfo, spawn=spawn_process,
                 cut=cutter.cut, half_rate=cutter.half_rate,
                 disk_free=disk_free,
                 apply_controls=camera.apply_controls, probe_camera=probe_camera,
                 backoff_sleep=asyncio.sleep, ws_url="default", clock=time.monotonic,
                 scan_interval=SCAN_INTERVAL, report_interval=REPORT_INTERVAL,
                 event_interval=EVENT_INTERVAL, stall_seconds=STALL_SECONDS,
                 preview_seconds=PREVIEW_SECONDS):
        self.cfg = cfg
        self.session = session
        self.raceinfo = raceinfo
        self.spawn = spawn
        self.cut = cut
        self.half_rate = half_rate
        self.disk_free = disk_free
        self.apply_controls = apply_controls
        self.probe_camera = probe_camera
        self.backoff_sleep = backoff_sleep
        self.ws_url = cfg.ws_url if ws_url == "default" else ws_url
        self.clock = clock
        self.scan_interval = scan_interval
        self.report_interval = report_interval
        self.event_interval = event_interval
        self.stall_seconds = stall_seconds
        self.preview_seconds = preview_seconds
        self._preview_wanted_at = None   # clock time DerbyNet last said preview_wanted
        self.preview_active = False      # whether the current ffmpeg writes preview.jpg

        self.settings = camera.load_settings(cfg.state_dir)
        self.seg_dir = Path(cfg.shm_dir) / "segments"
        self.status_path = Path(cfg.shm_dir) / "status.json"
        self.index = buffer.SegmentIndex(self.seg_dir, self.settings["buffer_seconds"])
        self.backoff = Backoff()
        self.fps_meter = FpsMeter()
        self.proc = None
        self._proc_started_at = 0.0
        self._newest_segment = None     # (path) of the current ffmpeg's newest segment
        self._newest_segment_at = None  # when it appeared
        self._proc_live = False         # False from the moment we stop trusting proc
        self.healthy = False
        self.camera_missing = False

        # Heat state, from the replay commands.
        self.heat = None
        self.race_start = None
        self.armed = True

        # From DerbyNet.
        self.record_after_ms = DEFAULT_RECORD_AFTER_MS
        self.skipback_ms = DEFAULT_SKIPBACK_MS
        self.video_dir = None
        self.free_bytes = None
        self.logged_in = False
        self._event_sig = None

        self.cameras, self.formats, self.controls = [], [], {}
        self.cut_failed_at = None
        self.last_window = None
        self.last_clip = None
        self.last_report = None
        self.pending = set()
        self._stop = asyncio.Event()
        self._restart = asyncio.Event()
        self._report_lock = asyncio.Lock()
        self._throttle = _Throttle()

    # ------------------------------------------------------------ status ---

    def fps_threshold(self) -> float:
        return LOW_FPS * float(self.settings.get("fps", 120)) / 120.0

    def state(self):
        """("ok", "") or ("trouble", text)."""
        now = self.clock()
        if not self.healthy:
            return ("trouble", "camera missing" if self.camera_missing else "ffmpeg restarting")
        if self.free_bytes is not None and self.free_bytes < LOW_DISK_BYTES:
            return ("trouble", "disk below 2 GiB")
        if self.fps_meter.low_for(now) >= LOW_FPS_SECONDS:
            return ("trouble", "low frame rate %d" % round(self.fps_meter.fps(now) or 0))
        if self.cut_failed_at is not None and now - self.cut_failed_at < CUT_FAILED_SECONDS:
            return ("trouble", "cut failed")
        return ("ok", "")

    def build_report(self) -> dict:
        state, trouble = self.state()
        fps = self.fps_meter.fps(self.clock())
        return {"state": state, "trouble": trouble,
                "fps": None if fps is None else round(fps, 1),
                "free_bytes": self.free_bytes,
                "cameras": self.cameras, "formats": self.formats, "controls": self.controls,
                "settings": self.settings,
                "preview": bool(self.preview_active and self._proc_live and self.healthy),
                "video_directory": None if self.video_dir is None else str(self.video_dir),
                "last_clip": self.last_clip}

    # -------------------------------------------------------------- main ---

    def stop(self):
        self._stop.set()

    async def idle(self):
        """Waits until no clip is being cut or announced (for tests)."""
        while self.pending:
            await asyncio.gather(*list(self.pending), return_exceptions=True)

    async def run(self):
        os.makedirs(self.seg_dir, exist_ok=True)
        loops = [self._supervise(), self._scan_loop(), self._report_loop(), self._event_loop()]
        if self.ws_url:
            loops.append(self._ws_loop())
        tasks = [asyncio.get_running_loop().create_task(c) for c in loops]
        try:
            await self._stop.wait()
        finally:
            for t in tasks + list(self.pending):
                t.cancel()
            await asyncio.gather(*tasks, *self.pending, return_exceptions=True)
            if self.proc is not None:
                await self._terminate(self.proc)

    # ---------------------------------------------------------- ffmpeg ---

    def request_restart(self):
        self._restart.set()

    def _preview_desired(self) -> bool:
        """A USB camera's preview is always on: it is a stream copy of the
        camera's own JPEGs (no measurable CPU on the venue PC), and toggling it
        would restart ffmpeg and empty the replay buffer whenever the setup
        page opens or closes.  A decoded preview (test source, RTSP) costs CPU,
        so it runs only while the setup page wants it, or did within
        preview_seconds."""
        if self.settings["source"].get("kind", "usb") == "usb":
            return True
        return (self._preview_wanted_at is not None
                and self.clock() - self._preview_wanted_at < self.preview_seconds)

    def _sync_preview(self):
        """Restarts ffmpeg to switch the preview output on or off.  Like a
        settings change this is deliberate: no backoff.  Nothing to do while
        ffmpeg isn't running; the next start uses the current answer."""
        if self._proc_live and self._preview_desired() != self.preview_active:
            log.info("restarting ffmpeg to turn the preview %s",
                     "off" if self.preview_active else "on")
            self.request_restart()

    async def _sleep_or_restart(self, delay):
        """Backoff sleep, cut short by a settings change."""
        sleeper = asyncio.ensure_future(self.backoff_sleep(delay))
        waiter = asyncio.ensure_future(self._restart.wait())
        try:
            await asyncio.wait({sleeper, waiter}, return_when=asyncio.FIRST_COMPLETED)
        finally:
            sleeper.cancel()
            waiter.cancel()
        self._restart.clear()

    async def _terminate(self, proc):
        if proc.returncode is not None:
            return
        try:
            proc.terminate()
        except ProcessLookupError:
            return
        try:
            await asyncio.wait_for(proc.wait(), KILL_WAIT)
        except asyncio.TimeoutError:
            try:
                proc.kill()
            except ProcessLookupError:
                pass
            await proc.wait()

    async def _supervise(self):
        while True:
            self.healthy = False
            try:
                restarted = await self._run_ffmpeg_once()
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("ffmpeg supervisor")
                restarted = False
            self.healthy = False
            if not restarted:
                await self._sleep_or_restart(self.backoff.next())

    async def _run_ffmpeg_once(self) -> bool:
        """Starts ffmpeg and waits for it to exit.  True if it was stopped for
        a settings change (restart at once), False if it failed (back off)."""
        self._restart.clear()
        settings = json.loads(json.dumps(self.settings))
        src = settings["source"]
        usb = src.get("kind", "usb") == "usb"
        if usb and not os.path.exists(src.get("device", "")):
            if not self.camera_missing:
                log.warning("camera missing: %s", src.get("device"))
            self.camera_missing = True
            return False
        self.camera_missing = False
        self.index = buffer.SegmentIndex(self.seg_dir, settings["buffer_seconds"])
        os.makedirs(self.seg_dir, exist_ok=True)
        await asyncio.to_thread(self.index.reset)
        try:   # a preview from an earlier ffmpeg (-y below overwrites it anyway)
            os.unlink(os.path.join(self.cfg.shm_dir, "preview.jpg"))
        except OSError:
            pass
        if usb:  # every camera open: 60 Hz, manual exposure, gain, white balance
            if not await asyncio.to_thread(self.apply_controls, src["device"], settings):
                log.warning("could not set camera controls on %s", src["device"])
        self.preview_active = self._preview_desired()
        # -y: with -nostdin, ffmpeg exits rather than overwrite an existing
        # output file, and image2 -update 1 needs to overwrite preview.jpg.
        # (The segment muxer and its list overwrite their files regardless.)
        argv = (["ffmpeg", "-nostdin", "-y", "-progress", "pipe:1", "-nostats"]
                + pipeline.ffmpeg_args(settings, self.seg_dir,
                                       preview_dir=self.cfg.shm_dir if self.preview_active else None))
        try:
            proc = await self.spawn(argv)
        except OSError as e:
            log.error("cannot start ffmpeg: %s", e)
            return False
        self._newest_segment = self._newest_segment_at = None
        self._proc_live = True
        self._proc_started_at = self.clock()
        self.proc = proc
        self.fps_meter.reset()
        log.info("ffmpeg started (pid %s)", getattr(proc, "pid", "?"))
        readers = []
        stderr_tail = collections.deque(maxlen=20)
        if getattr(proc, "stdout", None) is not None:
            readers.append(asyncio.ensure_future(self._read_progress(proc.stdout)))
        if getattr(proc, "stderr", None) is not None:
            readers.append(asyncio.ensure_future(self._read_stderr(proc.stderr, stderr_tail)))
        exit_wait = asyncio.ensure_future(proc.wait())
        restart_wait = asyncio.ensure_future(self._restart.wait())
        stall_wait = asyncio.ensure_future(self._watch_stall(proc))
        try:
            await asyncio.wait({exit_wait, restart_wait, stall_wait},
                               return_when=asyncio.FIRST_COMPLETED)
            restarting = restart_wait.done() and not exit_wait.done()
            stalled = stall_wait.done() and not exit_wait.done() and not restarting
            # From here on this process is never healthy again, even while it
            # takes up to KILL_WAIT to die with its old segments still indexed.
            self._proc_live = False
            self.healthy = False
            if restarting:
                log.info("restarting ffmpeg for new settings")
                self._restart.clear()
            elif stalled:
                log.warning("ffmpeg stalled: no new segment for %s s; killing it",
                            self.stall_seconds)
            await self._terminate(proc)
            if not restarting and not stalled:
                log.warning("ffmpeg exited with %s%s", proc.returncode,
                            (": " + " | ".join(stderr_tail)) if stderr_tail else "")
            return restarting
        finally:
            self._proc_live = False
            exit_wait.cancel()
            restart_wait.cancel()
            stall_wait.cancel()
            if readers:
                await asyncio.wait(readers, timeout=1)
            for r in readers:
                r.cancel()

    async def _watch_stall(self, proc):
        """Returns when proc has written no new segment for stall_seconds (counted
        from its start until the first one, which covers ffmpeg's start-up gap).
        A hung camera or encoder is then handled exactly like an exit."""
        while True:
            await asyncio.sleep(min(self.scan_interval, self.stall_seconds / 4))
            if self.proc is not proc:
                return
            last = self._newest_segment_at
            if last is None:
                last = self._proc_started_at
            if self.clock() - last > self.stall_seconds:
                return

    async def _read_progress(self, stream):
        block = {}
        while True:
            line = await stream.readline()
            if not line:
                return
            k, _, v = line.decode(errors="replace").strip().partition("=")
            if k == "progress":
                self.fps_meter.feed(block, self.clock(), self.fps_threshold())
                block = {}
            elif k:
                block[k] = v.strip()

    async def _read_stderr(self, stream, tail):
        while True:
            line = await stream.readline()
            if not line:
                return
            text = line.decode(errors="replace").rstrip()
            if text:
                tail.append(text)
                log.info("ffmpeg: %s", text)

    async def _scan_loop(self):
        while True:
            try:
                now = self.clock()
                self.index.scan(now)
                proc = self.proc
                segs = self.index.covering(-math.inf, math.inf)
                if segs and segs[-1] != self._newest_segment:
                    self._newest_segment = segs[-1]
                    self._newest_segment_at = now
                if (not self.healthy and self._proc_live and proc is not None
                        and proc.returncode is None
                        and self._newest_segment_at is not None
                        and self._newest_segment_at >= self._proc_started_at
                        and segs):
                    self.healthy = True
                    self.backoff.reset()
                    log.info("recording")
            except Exception:
                log.exception("segment scan")
            await asyncio.sleep(self.scan_interval)

    # -------------------------------------------------------- commands ---

    async def handle_message(self, msg):
        if not isinstance(msg, dict):
            return
        topic = msg.get("topic")
        if topic not in (CMD_TOPIC, CONTROL_TOPIC):
            return
        if msg.get("trusted") is not True:
            log.warning("ignoring untrusted %s message", topic)
            return
        if topic == CMD_TOPIC:
            self.handle_command(msg.get("cmd"))
        else:
            await self.handle_control(msg)

    def handle_command(self, cmd):
        if not isinstance(cmd, str):
            return
        now = self.clock()
        parts = cmd.split()
        if not parts:
            return
        verb = parts[0]
        log.info("command: %s", cmd)
        if verb == "START":
            self.heat = cmd.strip()[len("START"):].strip() or None
            self.race_start = None
            self.armed = True
        elif verb == "RACE_STARTS":
            self.race_start = now
            self.armed = True
        elif verb == "CANCEL":
            # Forget the gate time, and ignore any later REPLAY until the next
            # START or RACE_STARTS (a rerun then cuts from its new start).  A
            # REPLAY already received is NOT dropped: when the timer reports
            # FINISHED, DerbyNet sends REPLAY, CANCEL, START <next heat> in that
            # order within the same request (action.timer-message.inc calls
            # send_replay_REPLAY, then advance_heat in inc/autoadvance.inc sends
            # CANCEL and START), so dropping the pending cut here would lose
            # every clip.
            self.race_start = None
            self.armed = False
        elif verb == "REPLAY":
            if not self.armed:
                log.info("REPLAY after CANCEL: no clip")
                return
            self._start_clip(now, self.race_start, _int(parts, 1, self.skipback_ms),
                             self.record_after_ms, self.heat, test=False)
        elif verb == "TEST":
            # The last skipback, plus replay-record-after like a real heat.
            self._start_clip(now, None, _int(parts, 1, self.skipback_ms),
                             self.record_after_ms, None, test=True)

    def _start_clip(self, replay_at, race_start, skipback_ms, record_after_ms, heat, test):
        if not self.healthy:
            log.warning("replay skipped: not recording (%s)", self.state()[1])
            return
        if self.free_bytes is not None and self.free_bytes < LOW_DISK_BYTES:
            log.warning("replay skipped: disk below 2 GiB")
            return
        t = asyncio.get_running_loop().create_task(
            self._clip(replay_at, race_start, skipback_ms, record_after_ms, heat, test))
        self.pending.add(t)
        t.add_done_callback(self.pending.discard)

    def _cut_failed(self, why, *args):
        log.error("cut failed: " + why, *args)
        self.cut_failed_at = self.clock()

    async def _clip(self, *args):
        """A failed cut is reported and skipped, whatever the failure."""
        try:
            await self._clip_body(*args)
        except asyncio.CancelledError:
            raise
        except Exception as e:
            log.exception("clip task")
            self._cut_failed("unexpected error: %s", e)

    async def _clip_body(self, replay_at, race_start, skipback_ms, record_after_ms, heat, test):
        buf = int(self.settings["buffer_seconds"])
        latency = int(self.settings.get("latency_ms", 0) or 0) / 1000.0
        start, end = cutter.window(race_start, replay_at, skipback_ms, record_after_ms, buf)
        start += latency
        end += latency + self.scan_interval   # scan lag never truncates the clip
        self.last_window = {"race_start": race_start, "replay_at": replay_at,
                            "start": start, "end": end}
        await asyncio.sleep(max(0.0, end - self.clock()))
        # Wait for the segment holding the end to close (it is then in
        # ffmpeg's segment list), at most CLOSE_WAIT past the end.
        deadline = end + CLOSE_WAIT
        while self.clock() < deadline:
            plan = self._plan(start, end)
            if plan is not None and plan[3]:
                break
            if self.proc is None or self.proc.returncode is not None:
                break
            await asyncio.sleep(self.scan_interval / 2)
        else:
            log.warning("the segment holding the clip's end never closed; cutting what there is")

        video_dir = self.video_dir
        if video_dir is None:
            return self._cut_failed("no video-directory")
        try:
            free = await asyncio.to_thread(self.disk_free, video_dir)
            self.free_bytes = free
        except OSError as e:
            return self._cut_failed("video-directory %s: %s", video_dir, e)
        if free < LOW_DISK_BYTES:
            log.warning("replay skipped: disk below 2 GiB")
            return
        plan = await asyncio.to_thread(self._plan, start, end)
        if plan is None:
            return self._cut_failed("no segments for the window")
        segments, offset, length, _ = plan
        name = clip_name(heat, test)
        out = Path(video_dir) / name
        n = 2
        while out.exists():
            out = Path(video_dir) / ("%s_%d.mp4" % (name[:-4], n))
            n += 1
        try:
            await asyncio.to_thread(self.cut, segments, out, start=offset, duration=length)
        except Exception as e:   # CutError, OSError...
            return self._cut_failed("%s: %s", out.name, e)
        try:
            await asyncio.to_thread(self.half_rate, out)
        except Exception as e:
            self._cut_failed("60 fps copy of %s: %s", out.name, e)
        self.last_clip = out.name
        await self._announce(out.name, "test" if test else (heat or ""), int(self.settings["fps"]),
                             int(round(length * 1000)))

    def _plan(self, start, end):
        """(segments, offset, length, complete) for the window [start, end]
        on the recorder's clock, or None if no closed segment overlaps it.
        Reads ffmpeg's segment list only; runs no subprocess.

        Segments are chosen and trimmed in video time, from the list's
        start/end of each closed segment.  Video time maps to the clock by one
        offset: a segment's file can't appear before its first frame was
        captured, and late appearances (scan lag, a bursty pipeline) only make
        appeared - start bigger, so the smallest value over the listed
        segments is the best estimate.  complete is False while the window end
        is past the last closed segment (cut later, or cut what there is)."""
        listed = self.index.read_list()
        segs = sorted(((p, a) + listed[p.name] for p, a in self.index.ordered()
                       if p.name in listed), key=lambda x: x[2])
        if not segs:
            return None
        offset = min(a - vs for _, a, vs, _ in segs)
        want_start, want_end = start - offset, end - offset
        last_end = segs[-1][3]
        v_end = min(want_end, last_end)
        chosen = [x for x in segs if x[3] > want_start and x[2] < v_end]
        if not chosen:
            return None
        v_start = max(want_start, chosen[0][2])
        return ([x[0] for x in chosen], v_start - chosen[0][2], v_end - v_start,
                want_end <= last_end)

    async def _announce(self, file, heat, fps, duration_ms):
        # Each report marks the replay CONNECTED; without that, DerbyNet drops
        # the PLAY_CLIP.
        await self._report_once()
        for attempt in (1, 2):
            try:
                if not self.logged_in:
                    await asyncio.to_thread(self.session.login)
                    self.logged_in = True
                r = await asyncio.to_thread(self.session.announce, file, heat, fps, duration_ms)
            except server.NotAuthorized:
                self.logged_in = False
                continue
            except Exception as e:
                log.error("announcing %s failed: %s", file, e)
                return
            if r.get("sent"):
                log.info("clip %s announced: %s", file, r.get("url"))
            else:
                log.warning("clip %s announced, but DerbyNet's replay state wasn't connected,"
                            " so no display was told", file)
            return
        log.error("announcing %s failed: not authorized", file)

    async def handle_control(self, msg):
        typ = msg.get("type")
        try:
            if typ == "rescan":
                await self._probe()
            elif typ == "settings":
                await self._apply_settings(msg.get("settings"),
                                           msg.get("save") in (1, "1", True))
        except Exception:
            log.exception("control message %s", typ)

    async def _apply_settings(self, new, save):
        if not isinstance(new, dict):
            return
        defaults = camera.default_settings()
        changed = set()
        for k, v in new.items():
            if k not in defaults:
                continue
            if k == "source" and isinstance(v, dict):
                v = dict(self.settings["source"], **v) if v.get("kind") in (
                    None, self.settings["source"].get("kind")) else dict(v)
            if not _valid_setting(k, v, defaults[k]):
                log.warning("ignoring bad setting %s=%r", k, v)
                continue
            if self.settings.get(k) != v:
                self.settings[k] = v
                changed.add(k)
        if changed:
            log.info("settings changed: %s", ", ".join(sorted(changed)))
        if changed & RESTART_KEYS:
            self.request_restart()
            if "source" in changed:
                await self._probe()
        elif changed & CONTROL_KEYS:
            src = self.settings["source"]
            if src.get("kind", "usb") == "usb":
                if not await asyncio.to_thread(self.apply_controls, src.get("device", ""),
                                               self.settings):
                    log.warning("could not set camera controls")
        if save:
            await asyncio.to_thread(camera.save_settings, self.cfg.state_dir, self.settings)
            log.info("settings saved")

    async def _probe(self):
        try:
            self.cameras, self.formats, self.controls = await asyncio.to_thread(
                self.probe_camera, self.settings)
        except Exception as e:
            log.warning("camera probe failed: %s", e)

    async def _ws_loop(self):
        from websockets.asyncio.client import connect
        delay = 1
        while True:
            try:
                async with connect(self.ws_url, open_timeout=5, max_size=2 ** 20) as ws:
                    await ws.send(json.dumps({"subscriber": SUBSCRIBER,
                                              "topics": [CMD_TOPIC, CONTROL_TOPIC]}))
                    log.info("connected to %s", self.ws_url)
                    self._throttle.clear("ws")
                    delay = 1
                    async for raw in ws:
                        try:
                            msg = json.loads(raw)
                        except ValueError:
                            continue
                        await self.handle_message(msg)
            except asyncio.CancelledError:
                raise
            except Exception as e:
                self._throttle.warn("ws", "WebSocket %s: %s", self.ws_url, e)
            await asyncio.sleep(delay)
            delay = min(delay * 2, 10)

    # ----------------------------------------------------- server, event ---

    async def _report_loop(self):
        await self._probe()
        while True:
            await self._report_once()
            self._sync_preview()
            await asyncio.sleep(self.report_interval)

    async def _report_once(self):
        async with self._report_lock:
            try:
                if self.video_dir is not None:
                    try:
                        self.free_bytes = await asyncio.to_thread(self.disk_free, self.video_dir)
                    except OSError:
                        self.free_bytes = None
                report = self.build_report()
                self.last_report = report
                self._write_status(report)
                if not self.logged_in:
                    await asyncio.to_thread(self.session.login)
                    self.logged_in = True
                resp = await asyncio.to_thread(self.session.report, report)
                self._throttle.clear("report")
            except server.NotAuthorized:
                self.logged_in = False
                self._throttle.warn("report", "report: not authorized; logging in again")
                return
            except Exception as e:
                self._throttle.warn("report", "report failed: %s", e)
                return
            if isinstance(resp, dict) and resp.get("preview_wanted"):
                self._preview_wanted_at = self.clock()
            for key, attr in (("record_after_ms", "record_after_ms"),
                              ("skipback_ms", "skipback_ms")):
                v = resp.get(key) if isinstance(resp, dict) else None
                if isinstance(v, int) and not isinstance(v, bool) and v >= 0:
                    setattr(self, attr, v)

    def _write_status(self, report):
        try:
            # Owner-only: the settings in the report can hold an RTSP url with
            # a password.  Only the recorder and root (--status) read it.
            tmp = self.status_path.with_suffix(".tmp")
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            os.fchmod(fd, 0o600)   # a leftover tmp keeps its old mode otherwise
            with os.fdopen(fd, "w") as f:
                f.write(json.dumps(report, indent=1))
            os.replace(tmp, self.status_path)
        except OSError as e:
            self._throttle.warn("status", "cannot write %s: %s", self.status_path, e)

    def raceinfo_keys(self) -> dict:
        return {"_websocket_url": urllib.parse.urlparse(self.cfg.ws_url).path or "/derbynet/ws",
                "_ws_trigger_port": self.cfg.ws_trigger,
                "replay-clip-mode": "1"}

    async def _event_loop(self):
        path = raceinfo_client.config_database_path(self.cfg.website_dir, self.cfg.config_dir)
        while True:
            try:
                await self._event_check(path)
            except Exception as e:
                self._throttle.warn("event", "event database check failed: %s", e)
            await asyncio.sleep(self.event_interval)

    async def _event_check(self, path):
        sig = await asyncio.to_thread(raceinfo_client.event_signature, path)
        if sig is None:
            self._throttle.warn("nodb", "no event database (%s)", path)
            return
        if sig != self._event_sig:
            for k, v in self.raceinfo_keys().items():
                await asyncio.to_thread(self.raceinfo.set, k, v)
            self._event_sig = sig
            log.info("event database (re)read: RaceInfo replay keys written")
        vd = await asyncio.to_thread(self.raceinfo.get, "video-directory")
        new = Path(vd) if vd else None
        if new != self.video_dir:
            log.info("video-directory: %s", new)
            self.video_dir = new


def _int(parts, i, default):
    try:
        return max(0, int(parts[i]))
    except (IndexError, ValueError):
        return default


def main(argv=None):
    ap = argparse.ArgumentParser(prog="derbynet-replay",
                                 description="DerbyNet replay recorder service")
    ap.add_argument("--config", default=config.DEFAULT_PATH)
    ap.add_argument("--status", action="store_true", help="print the last report as JSON")
    args = ap.parse_args(argv)
    cfg = config.load(args.config)
    if args.status:
        p = Path(cfg.shm_dir) / "status.json"
        try:
            print(json.dumps(json.loads(p.read_text()), indent=2))
        except (OSError, ValueError) as e:
            print("no status (is the recorder running?): %s" % e, file=sys.stderr)
            return 1
        return 0
    logging.basicConfig(level=logging.INFO, stream=sys.stderr,
                        format="%(asctime)s %(levelname)s %(message)s")

    async def go():
        rec = Recorder(cfg,
                       session=server.Session(cfg.server_url, cfg.timer_user, cfg.timer_password),
                       raceinfo=raceinfo_client.RaceInfo(cfg.website_dir, cfg.config_dir, cfg.php))
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(sig, rec.stop)
        await rec.run()

    asyncio.run(go())
    return 0
