"""Recorder service tests, with a fake ffmpeg, fake DerbyNet session and fake
cutter.  Each test runs its own event loop (no pytest-asyncio here)."""
import asyncio
import json
import os
import re
import shutil
import sqlite3
import time
from pathlib import Path

import pytest

from derbynet_replay import config, cutter, service, raceinfo_client

GiB = 1024 ** 3
REPO = Path(__file__).resolve().parents[3]


# ------------------------------------------------------------------ fakes ---

def write_segment_list(seg_dir, entries):
    """What ffmpeg's -segment_list csv does: rewrite the whole list, atomically."""
    tmp = Path(seg_dir) / "segments.csv.tmp"
    tmp.write_text("".join("%s,%.6f,%.6f\n" % e for e in entries))
    os.replace(tmp, Path(seg_dir) / "segments.csv")


class FakeProc:
    """Writes a 0.1 s segment every 0.1 s into the segment directory until
    stopped, listing each one in segments.csv when the next one starts."""

    def __init__(self, seg_pattern, mode, term_delay=0):
        self.pattern = seg_pattern
        self.term_delay = term_delay      # a hung v4l2 read: SIGTERM takes a while
        self.terminated = False
        self.returncode = None
        self.stdout = None
        self.stderr = None
        self._done = asyncio.Event()
        self.paused = False
        if mode == "exit":
            self.returncode = 1
            self._done.set()
        elif mode == "stall":      # alive, but never writes a segment
            self.paused = True
            self._task = asyncio.get_running_loop().create_task(self._write())
        else:
            self._task = asyncio.get_running_loop().create_task(self._write())

    async def _write(self):
        n = 0
        listed = []
        while not self._done.is_set():
            if not self.paused:
                if n:
                    listed.append((os.path.basename(self.pattern % (n - 1)),
                                   (n - 1) * 0.1, n * 0.1))
                    write_segment_list(os.path.dirname(self.pattern), listed)
                Path(self.pattern % n).write_bytes(b"x" * 100)
                n += 1
            try:
                await asyncio.wait_for(self._done.wait(), 0.1)
            except asyncio.TimeoutError:
                pass

    def exit(self, code=1):
        if self.returncode is None:
            self.returncode = code
        self._done.set()

    def pause(self):
        self.paused = True

    def terminate(self):
        self.terminated = True
        if self.term_delay:
            asyncio.get_running_loop().call_later(self.term_delay, self.exit, -15)
        else:
            self.exit(-15)

    def kill(self):
        self.exit(-9)

    async def wait(self):
        await self._done.wait()
        return self.returncode


class FakeFfmpeg:
    def __init__(self):
        self.modes = []          # per spawn: "run" or "exit"; default "run"
        self.procs = []
        self.argvs = []
        self.files_at_spawn = []
        self.term_delay = 0

    async def spawn(self, argv):
        pattern = next(a for a in argv if a.endswith("seg%06d.ts"))   # not argv[-1]: the preview may follow
        self.files_at_spawn.append(sorted(os.listdir(os.path.dirname(pattern))))
        mode = self.modes.pop(0) if self.modes else "run"
        p = FakeProc(pattern, mode, self.term_delay)
        self.argvs.append(argv)
        self.procs.append(p)
        return p


class FakeSession:
    def __init__(self, record_after_ms=200):
        self.record_after_ms = record_after_ms
        self.logins = 0
        self.reports = []
        self.announced = []
        self.sent = True
        self.preview_wanted = False

    def login(self):
        self.logins += 1

    def report(self, report):
        self.reports.append(json.loads(json.dumps(report)))
        return {"record_after_ms": self.record_after_ms, "skipback_ms": 4000,
                "preview_wanted": self.preview_wanted}

    def announce(self, file, heat, fps, duration_ms):
        self.announced.append({"file": file, "heat": heat, "fps": fps,
                               "duration_ms": duration_ms})
        return {"sent": self.sent, "url": "video.php/" + file}


class FakeRaceInfo:
    def __init__(self, video_dir):
        self.values = {"video-directory": str(video_dir)}
        self.sets = []

    def get(self, key):
        return self.values.get(key)

    def set(self, key, value):
        self.sets.append((key, value))
        self.values[key] = value


class FakeCutter:
    def __init__(self):
        self.cuts = []
        self.halves = []
        self.half_fails = False

    def cut(self, segments, out, start=0.0, duration=None):
        segments = list(segments)
        assert segments, "cut called with no segments"
        for s in segments:
            assert Path(s).exists()
        self.cuts.append((segments, Path(out)))
        Path(out).write_bytes(b"clip")

    def half_rate(self, clip):
        clip = Path(clip)
        if self.half_fails:
            raise cutter.CutError("boom")
        out = clip.with_name(clip.stem + "_60fps.mp4")
        out.write_bytes(b"half")
        self.halves.append(out)
        return out


class Gate:
    """A backoff sleep the test releases one step at a time."""

    def __init__(self, auto=False):
        self.delays = []
        self.auto = auto
        self._sem = asyncio.Semaphore(0)

    async def sleep(self, d):
        self.delays.append(d)
        if self.auto:
            await asyncio.sleep(0.01)
        else:
            await self._sem.acquire()

    def release(self):
        self._sem.release()


class Env:
    def __init__(self, tmp, disk_free=100 * GiB, record_after_ms=200, backoff_auto=True,
                 raceinfo=None, cfg_extra=None, source=None, stall_seconds=5,
                 preview_seconds=60):
        self.tmp = Path(tmp)
        self.videos = self.tmp / "videos"
        self.videos.mkdir(parents=True)
        (self.tmp / "config").mkdir()
        (self.tmp / "config" / "config-database.inc").write_text(
            "<?php $db = new PDO('sqlite:/nowhere'); ?>\n")
        self.cfg = config.Config(state_dir=str(self.tmp / "state"),
                                 shm_dir=str(self.tmp / "shm"),
                                 website_dir=str(self.tmp / "website"),
                                 config_dir=str(self.tmp / "config"))
        for k, v in (cfg_extra or {}).items():
            setattr(self.cfg, k, v)
        settings = {"source": source or {"kind": "test"}, "encoder": "software"}
        self.saved = settings
        os.makedirs(self.cfg.state_dir)
        (Path(self.cfg.state_dir) / "camera.json").write_text(json.dumps(settings))
        self.ff = FakeFfmpeg()
        self.session = FakeSession(record_after_ms)
        self.raceinfo = raceinfo or FakeRaceInfo(self.videos)
        self.cutter = FakeCutter()
        self.free = disk_free
        self.controls = []
        self.gate = Gate(auto=backoff_auto)
        self.rec = service.Recorder(
            self.cfg, session=self.session, raceinfo=self.raceinfo,
            spawn=self.ff.spawn, cut=self.cutter.cut, half_rate=self.cutter.half_rate,
            disk_free=lambda p: self.free,
            apply_controls=lambda dev, s: self.controls.append((dev, dict(s))) or True,
            probe_camera=lambda s: ([], [], {}),
            backoff_sleep=self.gate.sleep, ws_url=None,
            scan_interval=0.05, report_interval=0.1, event_interval=0.1,
            stall_seconds=stall_seconds, preview_seconds=preview_seconds)


def run(coro):
    return asyncio.run(asyncio.wait_for(coro, 30))


async def started(env):
    task = asyncio.get_running_loop().create_task(env.rec.run())
    await until(lambda: env.rec.healthy, what="ffmpeg healthy")
    await until(lambda: env.rec.video_dir is not None, what="video dir known")
    await until(lambda: env.session.reports, what="first report")
    return task


async def stop(env, task):
    env.rec.stop()
    await asyncio.wait_for(task, 5)


async def until(pred, timeout=5.0, what="condition"):
    end = time.monotonic() + timeout
    while not pred():
        if time.monotonic() > end:
            raise AssertionError("timed out waiting for " + what)
        await asyncio.sleep(0.02)


def cmd(text, trusted=True):
    return {"url": "/derbynet/ws", "topic": "replay-commands", "type": "replay-cmd",
            "cmd": text, "trusted": trusted}


def control(settings, save=0, trusted=True):
    return {"url": "/derbynet/ws", "topic": "replay-recorder-control", "type": "settings",
            "settings": settings, "save": save, "trusted": trusted}


# ------------------------------------------------------------------ tests ---

def test_race_starts_then_replay_cuts_task6_window(tmp_path):
    async def go():
        env = Env(tmp_path)
        task = await started(env)
        await env.rec.handle_message(cmd("START Lions_Round1_Heat01"))
        t0 = time.monotonic()
        await env.rec.handle_message(cmd("RACE_STARTS 4000 2 50"))
        await asyncio.sleep(0.5)
        t1 = time.monotonic()
        await env.rec.handle_message(cmd("REPLAY 4000 2 50"))
        # DerbyNet sends CANCEL and the next START right after REPLAY.
        await env.rec.handle_message(cmd("CANCEL"))
        await env.rec.handle_message(cmd("START Lions_Round1_Heat02"))
        await env.rec.idle()
        assert len(env.cutter.cuts) == 1
        assert len(env.session.announced) == 1
        w = env.rec.last_window
        assert abs(w["race_start"] - t0) < 0.05 and abs(w["replay_at"] - t1) < 0.05
        start, end = cutter.window(w["race_start"], w["replay_at"], 4000, 200, 30)
        assert w["start"] == start
        assert w["end"] == pytest.approx(end + env.rec.scan_interval, abs=1e-6)
        segs, out = env.cutter.cuts[0]
        assert out.parent == env.videos
        assert re.fullmatch(r"Lions_Round1_Heat01_\d{8}-\d{6}\.mp4", out.name)
        a = env.session.announced[0]
        assert a["file"] == out.name and a["heat"] == "Lions_Round1_Heat01"
        assert a["fps"] == 120
        assert (env.videos / (out.stem + "_60fps.mp4")).exists()
        await stop(env, task)
    run(go())


def test_cancel_between_race_starts_and_replay_means_no_cut(tmp_path):
    async def go():
        env = Env(tmp_path)
        task = await started(env)
        await env.rec.handle_message(cmd("START H1"))
        await env.rec.handle_message(cmd("RACE_STARTS 4000 2 50"))
        await env.rec.handle_message(cmd("CANCEL"))
        await env.rec.handle_message(cmd("REPLAY 4000 2 50"))
        await env.rec.idle()
        await asyncio.sleep(0.4)
        assert env.cutter.cuts == [] and env.session.announced == []
        await stop(env, task)
    run(go())


def test_replay_without_race_starts_uses_skipback(tmp_path):
    async def go():
        env = Env(tmp_path)
        task = await started(env)
        await env.rec.handle_message(cmd("START H1"))
        await env.rec.handle_message(cmd("REPLAY 1500 2 50"))
        await env.rec.idle()
        w = env.rec.last_window
        assert w["race_start"] is None
        assert w["start"] == pytest.approx(w["replay_at"] - 1.5, abs=1e-6)
        assert len(env.session.announced) == 1
        await stop(env, task)
    run(go())


def test_rerun_after_cancel_cuts_from_new_start(tmp_path):
    async def go():
        env = Env(tmp_path)
        task = await started(env)
        await env.rec.handle_message(cmd("START H1"))
        await env.rec.handle_message(cmd("RACE_STARTS 4000 2 50"))
        await asyncio.sleep(0.3)
        await env.rec.handle_message(cmd("CANCEL"))
        await env.rec.handle_message(cmd("START H1"))
        t0 = time.monotonic()
        await env.rec.handle_message(cmd("RACE_STARTS 4000 2 50"))
        await env.rec.handle_message(cmd("REPLAY 4000 2 50"))
        await env.rec.idle()
        assert abs(env.rec.last_window["race_start"] - t0) < 0.05
        assert len(env.cutter.cuts) == 1
        await stop(env, task)
    run(go())


def test_untrusted_messages_are_ignored(tmp_path):
    async def go():
        env = Env(tmp_path)
        task = await started(env)
        gain = env.rec.settings["gain"]
        await env.rec.handle_message(control({"gain": gain + 7}, save=1, trusted=False))
        msg = control({"gain": gain + 7})
        del msg["trusted"]
        await env.rec.handle_message(msg)
        await env.rec.handle_message(dict(control({"gain": gain + 7}), trusted="true"))
        await env.rec.handle_message(cmd("TEST 2000 2 50", trusted=False))
        await env.rec.handle_message({"type": "offer", "sdp": "x"})   # signaling, no topic
        await env.rec.idle()
        assert env.rec.settings["gain"] == gain
        assert env.controls == []
        assert json.loads((Path(env.cfg.state_dir) / "camera.json").read_text()) == \
            {"source": {"kind": "test"}, "encoder": "software"}
        assert env.cutter.cuts == []
        await stop(env, task)
    run(go())


def test_trusted_settings_apply_controls_restart_and_save(tmp_path):
    async def go():
        dev = tmp_path / "usb-Global_Shutter_Camera-video-index0"   # stands in for the camera
        dev.write_text("")
        env = Env(tmp_path / "env", source={"kind": "usb", "device": str(dev)})
        task = await started(env)
        # Controls are set at every camera open.
        assert len(env.controls) == 1 and env.controls[0][0] == str(dev)
        assert env.controls[0][1]["mains_hz"] == 60
        gain = env.rec.settings["gain"]
        await env.rec.handle_message(control({"gain": gain + 7, "exposure": 15}))
        assert env.rec.settings["gain"] == gain + 7
        assert len(env.controls) == 2 and env.controls[-1][1]["gain"] == gain + 7
        assert env.controls[-1][1]["exposure"] == 15
        assert len(env.ff.procs) == 1            # control change: no restart
        assert json.loads((Path(env.cfg.state_dir) / "camera.json").read_text()) == \
            env.saved                            # save=0
        await env.rec.handle_message(control({"width": 640, "height": 360}, save=1))
        await until(lambda: len(env.ff.procs) == 2 and env.rec.healthy, what="restart")
        assert "-video_size 640x360" in " ".join(env.ff.argvs[-1])
        assert len(env.controls) == 3            # reapplied at the reopen
        saved = json.loads((Path(env.cfg.state_dir) / "camera.json").read_text())
        assert saved["width"] == 640 and saved["gain"] == gain + 7
        assert env.ff.files_at_spawn[-1] == []   # buffer reset at restart
        await env.rec.handle_message({"topic": "replay-recorder-control", "type": "rescan",
                                      "trusted": True})
        await stop(env, task)
    run(go())


def test_preview_starts_and_stops_with_a_deliberate_restart(tmp_path):
    async def go():
        env = Env(tmp_path, preview_seconds=0.5)
        task = await started(env)
        assert "preview.jpg" not in " ".join(env.ff.argvs[0])
        assert env.session.reports[-1]["preview"] is False
        env.session.preview_wanted = True
        await until(lambda: len(env.ff.procs) == 2 and env.rec.healthy, what="preview start")
        j = " ".join(env.ff.argvs[-1])
        assert str(Path(env.cfg.shm_dir) / "preview.jpg") in j and "-atomic_writing 1" in j
        # the recording output first, the preview after it
        assert env.ff.argvs[-1][-1].endswith("/preview.jpg")
        assert env.ff.argvs[-1].index(next(a for a in env.ff.argvs[-1]
                                           if a.endswith("/seg%06d.ts"))) < \
            env.ff.argvs[-1].index("image2")
        await until(lambda: env.session.reports[-1]["preview"] is True, what="preview reported")
        # Kept wanted: stays on, no further restarts.
        await asyncio.sleep(1.0)
        assert len(env.ff.procs) == 2
        # No longer wanted: stops preview_seconds later.
        env.session.preview_wanted = False
        await until(lambda: len(env.ff.procs) == 3 and env.rec.healthy, what="preview stop")
        assert "preview.jpg" not in " ".join(env.ff.argvs[-1])
        await until(lambda: env.session.reports[-1]["preview"] is False, what="preview off")
        # Deliberate restarts are not failures.
        assert env.gate.delays == [] and env.rec.backoff.next() == 1
        await stop(env, task)
    run(go())


def test_usb_preview_is_always_on_and_never_restarts_ffmpeg(tmp_path):
    """A USB camera's preview is a stream copy, so it runs all the time:
    opening or closing the setup page must never restart ffmpeg (which would
    empty the replay buffer)."""
    async def go():
        dev = tmp_path / "usb-cam-video-index0"
        dev.write_text("")
        env = Env(tmp_path / "env", preview_seconds=0.5,
                  source={"kind": "usb", "device": str(dev)})
        task = await started(env)
        j = " ".join(env.ff.argvs[0])
        assert str(Path(env.cfg.shm_dir) / "preview.jpg") in j and "-c:v copy" in j
        await until(lambda: env.session.reports[-1]["preview"] is True, what="preview reported")
        env.session.preview_wanted = True          # setup page opened
        await asyncio.sleep(0.5)
        env.session.preview_wanted = False         # closed
        await asyncio.sleep(1.5)                   # well past preview_seconds
        assert len(env.ff.procs) == 1
        assert env.session.reports[-1]["preview"] is True
        await stop(env, task)
    run(go())


def test_preview_after_ffmpeg_failure_recovers_with_preview(tmp_path):
    async def go():
        env = Env(tmp_path, preview_seconds=0.5)
        env.ff.modes = ["exit"]          # first start fails
        task = asyncio.get_running_loop().create_task(env.rec.run())
        env.session.preview_wanted = True
        await until(lambda: len(env.ff.procs) >= 2 and env.rec.healthy, what="recovered")
        assert "preview.jpg" in " ".join(env.ff.argvs[-1])
        await asyncio.sleep(0.3)
        assert len(env.ff.procs) <= 3 and env.rec.healthy   # at most one deliberate restart
        await stop(env, task)
    run(go())


def test_bad_rtsp_url_and_nonpositive_sizes_are_ignored(tmp_path):
    async def go():
        env = Env(tmp_path)
        task = await started(env)
        before = json.loads(json.dumps(env.rec.settings))
        for bad in ({"source": {"kind": "rtsp", "url": ""}},
                    {"source": {"kind": "rtsp", "url": "http://x/y"}},
                    {"source": {"kind": "rtsp"}},
                    {"width": 0}, {"height": 0}, {"fps": 0}, {"fps": 1.5}):
            await env.rec.handle_message(control(bad))
        await asyncio.sleep(0.3)
        assert env.rec.settings == before
        assert len(env.ff.procs) == 1
        await env.rec.handle_message(control({"source": {"kind": "rtsp", "url": "rtsp://h/s"}}))
        await until(lambda: len(env.ff.procs) == 2, what="restart for a good rtsp url")
        await stop(env, task)
    run(go())


def test_ffmpeg_exit_backoff_trouble_and_recovery(tmp_path):
    async def go():
        env = Env(tmp_path, backoff_auto=False)
        task = await started(env)
        assert env.rec.state() == ("ok", "")
        env.ff.modes = ["exit", "exit", "run"]
        env.ff.procs[-1].exit(1)                 # camera unplugged
        await until(lambda: env.gate.delays == [1], what="first backoff")
        assert env.rec.state() == ("trouble", "ffmpeg restarting")
        n = len(env.session.reports)
        await until(lambda: len(env.session.reports) > n + 1, what="report")
        assert env.session.reports[-1]["state"] == "trouble"
        assert env.session.reports[-1]["trouble"] == "ffmpeg restarting"
        await env.rec.handle_message(cmd("START H1"))
        await env.rec.handle_message(cmd("REPLAY 1000 2 50"))
        await env.rec.idle()
        await asyncio.sleep(0.3)
        assert env.cutter.cuts == [] and env.session.announced == []
        env.gate.release()
        await until(lambda: env.gate.delays == [1, 2], what="second backoff")
        env.gate.release()
        await until(lambda: env.gate.delays == [1, 2, 4], what="third backoff")
        env.gate.release()
        await until(lambda: env.rec.healthy, what="recovery")
        assert env.rec.state() == ("ok", "")
        assert all(f == [] for f in env.ff.files_at_spawn)   # reset() every start
        await until(lambda: env.session.reports[-1]["state"] == "ok", what="ok report")
        # A successful restart resets the backoff.
        env.ff.procs[-1].exit(1)
        await until(lambda: len(env.gate.delays) == 4, what="backoff after recovery")
        assert env.gate.delays[-1] == 1
        env.gate.release()
        await until(lambda: env.rec.healthy, what="second recovery")
        await stop(env, task)
    run(go())


def test_stalled_ffmpeg_is_killed_and_restarted(tmp_path):
    async def go():
        env = Env(tmp_path, backoff_auto=False, stall_seconds=0.6)
        task = await started(env)
        assert env.rec.state() == ("ok", "")
        first = env.ff.procs[-1]
        env.ff.modes = ["stall", "run"]
        first.pause()                            # camera hangs: alive, no segments
        await asyncio.sleep(0.4)
        assert first.returncode is None          # not yet: under the stall timeout
        await until(lambda: env.gate.delays == [1], what="stall detected")
        assert first.returncode == -15           # terminated
        assert env.rec.state() == ("trouble", "ffmpeg restarting")
        n = len(env.session.reports)
        await until(lambda: len(env.session.reports) > n + 1, what="report")
        assert (env.session.reports[-1]["state"],
                env.session.reports[-1]["trouble"]) == ("trouble", "ffmpeg restarting")
        await env.rec.handle_message(cmd("REPLAY 1000 2 50"))
        await env.rec.idle()
        assert env.cutter.cuts == []
        # The restart stalls from the start too: killed after the timeout.
        env.gate.release()
        await until(lambda: len(env.ff.procs) == 2, what="second spawn")
        await asyncio.sleep(0.3)
        assert env.ff.procs[1].returncode is None    # start-up gap is allowed
        await until(lambda: env.gate.delays == [1, 2], what="start-up stall")
        assert env.ff.procs[1].returncode == -15
        env.gate.release()
        await until(lambda: env.rec.healthy, what="recovery")
        assert all(f == [] for f in env.ff.files_at_spawn)   # reset() every start
        assert env.rec.state() == ("ok", "")
        await until(lambda: env.session.reports[-1]["state"] == "ok", what="ok report")
        await asyncio.sleep(1.0)                  # segments flowing: no false stall
        assert len(env.ff.procs) == 3 and env.ff.procs[-1].returncode is None
        await stop(env, task)
    run(go())


def test_slow_dying_stalled_ffmpeg_stays_unhealthy_and_backs_off(tmp_path):
    async def go():
        env = Env(tmp_path, backoff_auto=False, stall_seconds=0.6)
        env.ff.term_delay = 0.8                  # under KILL_WAIT: dies on SIGTERM, slowly
        task = await started(env)
        samples = []
        sampling = True

        async def sample():
            while sampling:
                samples.append((env.rec.healthy, env.rec.state()))
                await asyncio.sleep(0.02)

        env.ff.modes = ["stall", "stall", "run"]
        first = env.ff.procs[-1]
        first.pause()
        await until(lambda: first.terminated, what="stall detected")
        sampler = asyncio.get_running_loop().create_task(sample())
        # While it dies, with its old segments still indexed: no clip.
        await env.rec.handle_message(cmd("REPLAY 1000 2 50"))
        await until(lambda: env.gate.delays == [1], what="first backoff")
        assert first.returncode == -15
        for expect in ([1, 2], [1, 2, 4]):
            env.gate.release()
            await until(lambda: env.gate.delays == expect, timeout=8, what=str(expect))
        n = len(env.session.reports)
        await until(lambda: len(env.session.reports) > n + 1, what="report")
        sampling = False
        await sampler
        assert samples and all(h is False and st == ("trouble", "ffmpeg restarting")
                               for h, st in samples)
        assert all(r["state"] == "trouble" for r in env.session.reports[n:])
        await env.rec.idle()
        assert env.cutter.cuts == [] and env.session.announced == []
        env.gate.release()
        await until(lambda: env.rec.healthy, what="recovery")
        assert len(env.ff.procs) == 4
        await until(lambda: env.session.reports[-1]["state"] == "ok", what="ok report")
        await stop(env, task)
    run(go())


def test_unexpected_clip_error_is_reported_as_cut_failed(tmp_path, monkeypatch):
    async def go():
        env = Env(tmp_path)
        task = await started(env)

        def boom(*a, **k):
            raise RuntimeError("unexpected")
        monkeypatch.setattr(service, "clip_name", boom)
        await env.rec.handle_message(cmd("REPLAY 1000 2 50"))
        await env.rec.idle()
        assert env.cutter.cuts == [] and env.session.announced == []
        assert env.rec.state() == ("trouble", "cut failed")
        await until(lambda: env.session.reports[-1]["trouble"] == "cut failed", what="report")
        monkeypatch.undo()
        await env.rec.handle_message(cmd("START H2"))
        await env.rec.handle_message(cmd("REPLAY 1000 2 50"))   # service still running
        await env.rec.idle()
        assert len(env.session.announced) == 1
        await stop(env, task)
    run(go())


def test_backoff_caps_at_30():
    b = service.Backoff()
    assert [b.next() for _ in range(8)] == [1, 2, 4, 8, 16, 30, 30, 30]
    b.reset()
    assert b.next() == 1


def test_low_disk_reports_trouble_and_writes_no_clip(tmp_path):
    async def go():
        env = Env(tmp_path, disk_free=1 * GiB)
        task = await started(env)
        await until(lambda: env.session.reports[-1]["trouble"] == "disk below 2 GiB",
                    what="disk trouble")
        assert env.session.reports[-1]["state"] == "trouble"
        assert env.session.reports[-1]["free_bytes"] == 1 * GiB
        await env.rec.handle_message(cmd("START H1"))
        await env.rec.handle_message(cmd("REPLAY 1000 2 50"))
        await env.rec.idle()
        assert env.cutter.cuts == [] and env.session.announced == []
        assert list(env.videos.iterdir()) == []
        env.free = 2 * GiB          # exactly the threshold is enough
        await until(lambda: env.session.reports[-1]["state"] == "ok", what="ok")
        await stop(env, task)
    run(go())


def test_half_rate_failure_still_announces_and_reports_cut_failed(tmp_path):
    async def go():
        env = Env(tmp_path)
        env.cutter.half_fails = True
        env.session.sent = False      # replay state not connected: logged only
        task = await started(env)
        await env.rec.handle_message(cmd("REPLAY 1000 2 50"))
        await env.rec.idle()
        assert len(env.session.announced) == 1
        assert env.rec.state() == ("trouble", "cut failed")
        await until(lambda: env.session.reports[-1]["trouble"] == "cut failed", what="report")
        await stop(env, task)
    run(go())


def test_test_command_names_clip_test(tmp_path):
    async def go():
        env = Env(tmp_path)
        task = await started(env)
        await asyncio.sleep(0.3)
        await env.rec.handle_message(cmd("TEST 2000 2 50"))
        await env.rec.idle()
        assert len(env.cutter.cuts) == 1
        name = env.cutter.cuts[0][1].name
        assert re.fullmatch(r"test_\d{8}-\d{6}\.mp4", name)
        w = env.rec.last_window
        # record_after (200 ms from the fake report) applies to TEST too
        assert w["end"] - w["replay_at"] == pytest.approx(0.2 + env.rec.scan_interval, abs=1e-6)
        assert w["replay_at"] - w["start"] == pytest.approx(2.0, abs=1e-6)
        await stop(env, task)
    run(go())


def test_clip_names():
    assert service.sanitize_heat("Lions & Tigers_Round1_Heat01") == "Lions__Tigers_Round1_Heat01"
    assert service.sanitize_heat("../../etc") == "etc"
    assert service.sanitize_heat("") == "heat"
    assert service.sanitize_heat(None) == "heat"
    assert service.sanitize_heat("!!!") == "heat"
    assert len(service.sanitize_heat("x" * 100)) == 60


def test_event_keys_written_on_start_and_on_change(tmp_path):
    async def go():
        env = Env(tmp_path, cfg_extra={"ws_trigger": "8792:127.0.0.1"})
        task = await started(env)
        await until(lambda: len(env.raceinfo.sets) >= 3, what="keys")
        assert dict(env.raceinfo.sets) == {"_websocket_url": "/derbynet/ws",
                                           "_ws_trigger_port": "8792:127.0.0.1",
                                           "replay-clip-mode": "1"}
        await asyncio.sleep(0.3)
        assert len(env.raceinfo.sets) == 3       # unchanged file: no rewrite
        (Path(env.cfg.config_dir) / "config-database.inc").write_text(
            "<?php $db = new PDO('sqlite:/elsewhere'); ?>\n")
        await until(lambda: len(env.raceinfo.sets) == 6, what="rewrite")
        await stop(env, task)
    run(go())


# --------------------------------------------- RF 3, with real raceinfo.php ---

def make_db(path, video_dir):
    c = sqlite3.connect(path)
    c.execute("CREATE TABLE RaceInfo (raceinfoid INTEGER PRIMARY KEY, ItemKey VARCHAR(20), "
              "ItemValue VARCHAR(200))")
    c.execute("INSERT INTO RaceInfo(ItemKey, ItemValue) VALUES('video-directory', ?)",
              (str(video_dir),))
    c.commit()
    c.close()


def raceinfo_rows(path):
    c = sqlite3.connect(path)
    rows = dict(c.execute("SELECT ItemKey, ItemValue FROM RaceInfo"))
    c.close()
    return rows


@pytest.mark.skipif(shutil.which("php") is None, reason="no php")
def test_event_switch_rewrites_keys_in_new_database_and_moves_clips(tmp_path):
    async def go():
        a, b = tmp_path / "a", tmp_path / "b"
        a.mkdir()
        b.mkdir()
        make_db(tmp_path / "a.sqlite3", a)
        make_db(tmp_path / "b.sqlite3", b)
        confdir = tmp_path / "conf"
        confdir.mkdir()
        conf = confdir / "config-database.inc"
        conf.write_text("<?php\n$db = new PDO('sqlite:%s');\n?>\n" % (tmp_path / "a.sqlite3"))
        ri = raceinfo_client.RaceInfo(str(REPO / "website"), config_dir=str(confdir))
        env = Env(tmp_path / "env", raceinfo=ri,
                  cfg_extra={"config_dir": str(confdir), "ws_trigger": "8020:127.0.0.1"})
        # Env made its own config dir; point the recorder at ours.
        env.rec.cfg.config_dir = str(confdir)
        task = await started(env)
        keys = {"_websocket_url": "/derbynet/ws", "_ws_trigger_port": "8020:127.0.0.1",
                "replay-clip-mode": "1"}
        await until(lambda: all(raceinfo_rows(tmp_path / "a.sqlite3").get(k) == v
                                for k, v in keys.items()), what="keys in a")
        assert str(env.rec.video_dir) == str(a)
        await env.rec.handle_message(cmd("REPLAY 1000 2 50"))
        await env.rec.idle()
        assert len(list(a.glob("*.mp4"))) == 2      # clip and its 60 fps copy
        conf.write_text("<?php\n$db = new PDO('sqlite:%s');\n?>\n" % (tmp_path / "b.sqlite3"))
        await until(lambda: all(raceinfo_rows(tmp_path / "b.sqlite3").get(k) == v
                                for k, v in keys.items()), what="keys in b")
        await until(lambda: str(env.rec.video_dir) == str(b), what="video dir b")
        await env.rec.handle_message(cmd("REPLAY 1000 2 50"))
        await env.rec.idle()
        assert len(list(b.glob("*.mp4"))) == 2
        assert len(list(a.glob("*.mp4"))) == 2
        await stop(env, task)
    run(go())


@pytest.mark.skipif(shutil.which("php") is None, reason="no php")
def test_raceinfo_php_get_set(tmp_path):
    make_db(tmp_path / "d.sqlite3", "/v")
    (tmp_path / "config-database.inc").write_text(
        "<?php\n$db = new PDO('sqlite:%s');\n?>\n" % (tmp_path / "d.sqlite3"))
    ri = raceinfo_client.RaceInfo(str(REPO / "website"), config_dir=str(tmp_path))
    assert ri.get("video-directory") == "/v"
    assert ri.get("missing-key") is None
    ri.set("replay-clip-mode", "1")
    ri.set("replay-clip-mode", "0")
    assert raceinfo_rows(tmp_path / "d.sqlite3")["replay-clip-mode"] == "0"
    (tmp_path / "config-database.inc").write_text("<?php ?>\n")
    with pytest.raises(raceinfo_client.RaceInfoError):
        ri.get("video-directory")


# ------------------------------------------------- frame rate (venue fix a) ---

def progress_block(frame, dup, drop, out_time_us):
    return ("frame=%d\nfps=0.00\nstream_0_0_q=-0.0\nbitrate=N/A\ntotal_size=N/A\n"
            "out_time_us=%d\nout_time_ms=%d\nout_time=00:00:00.000000\n"
            "dup_frames=%d\ndrop_frames=%d\nspeed=1x\nprogress=continue\n"
            % (frame, out_time_us, out_time_us, dup, drop)).encode()


BURSTS = [4, 1, 2, 6, 1, 3, 1, 4, 2]   # blocks per burst, irregular


async def feed_bursty(env, camera_fps, seconds, check_from=7.0):
    """ffmpeg's -progress, every 0.5 s of video, at 120 fps CFR with duplicates
    filling in for a camera_fps camera, but arriving in irregular bursts:
    silence, then several blocks at once (as seen with VAAPI on the venue).
    On average the blocks still arrive in real time."""
    now = [100.0]
    env.rec.clock = lambda: now[0]
    stream = asyncio.StreamReader()
    reader = asyncio.get_running_loop().create_task(env.rec._read_progress(stream))
    readings = []
    k = 0
    b = 0
    while k * 0.5 < seconds:
        blocks_per_burst = BURSTS[b % len(BURSTS)]
        b += 1
        burst_every = blocks_per_burst * 0.5
        for _ in range(blocks_per_burst):
            k += 1
            t = k * 0.5
            frame = int(120 * t)
            dup = int(round((120 - camera_fps) * t))
            stream.feed_data(progress_block(frame, dup, 0, int(t * 1e6)))
        for _ in range(5):
            await asyncio.sleep(0)
        # sample like the 2 s report would, at several points between bursts
        for step in range(4):
            if k * 0.5 >= check_from:
                readings.append(env.rec.fps_meter.fps(now[0]))
                readings.append(env.rec.state())
            now[0] += burst_every / 4
    stream.feed_eof()
    await reader
    return readings


def test_fps_meter_bursty_progress_gives_the_camera_rate(tmp_path):
    async def go():
        env = Env(tmp_path)
        readings = await feed_bursty(env, 110, 30)
        fps = [r for r in readings if not isinstance(r, tuple)]
        states = [r for r in readings if isinstance(r, tuple)]
        assert fps and all(f is not None and abs(f - 110) < 1.0 for f in fps), fps
        assert all(not s[1].startswith("low frame rate") for s in states), states
    run(go())


def test_fps_meter_still_reports_a_slow_camera(tmp_path):
    async def go():
        env = Env(tmp_path)
        env.rec.healthy = True
        readings = await feed_bursty(env, 60, 30)
        fps = [r for r in readings if not isinstance(r, tuple)]
        assert all(abs(f - 60) < 1.0 for f in fps), fps
        assert readings[-1] == ("trouble", "low frame rate 60")
    run(go())


# ------------------------------------- TEST clip length, real cuts (venue c) ---

needs_ffmpeg = pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="no ffmpeg")


def encode_segments(d, n):
    from derbynet_replay import camera, pipeline
    s = camera.default_settings()
    s.update(encoder="software", width=320, height=180)
    s["source"] = {"kind": "test"}
    d.mkdir(parents=True, exist_ok=True)
    import subprocess
    subprocess.run(["ffmpeg", "-y"] + pipeline.ffmpeg_args(s, str(d), duration=n),
                   check=True, capture_output=True)
    return sorted(d.glob("seg*.ts"))


class ReplayingFfmpeg(FakeFfmpeg):
    """Plays pre-encoded 1 s segments into the buffer on a schedule:
    schedule(n) = seconds after start when segment n appears."""

    def __init__(self, files, schedule):
        super().__init__()
        self.files, self.schedule = files, schedule

    async def spawn(self, argv):
        p = await super().spawn(argv)
        p.paused = True       # no 0.1 s dummy segments

        src = {}
        for line in (self.files[0].parent / "segments.csv").read_text().splitlines():
            name, a, b = line.split(",")
            src[name] = (float(a), float(b))

        async def play():
            t0 = time.monotonic()
            listed = []
            for n, f in enumerate(self.files):
                await asyncio.sleep(max(0.0, t0 + self.schedule(n) - time.monotonic()))
                if p.returncode is not None:
                    return
                if n:   # the previous segment closes as this one starts
                    prev = self.files[n - 1].name
                    listed.append((os.path.basename(p.pattern % (n - 1)),) + src[prev])
                    write_segment_list(os.path.dirname(p.pattern), listed)
                tmp = Path(p.pattern % n + ".part")
                shutil.copyfile(f, tmp)
                os.replace(tmp, p.pattern % n)
        p._play = asyncio.get_running_loop().create_task(play())
        return p


def ffprobe_duration(path):
    import subprocess
    return float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                                 "-of", "csv=p=0", str(path)], capture_output=True, text=True,
                                check=True).stdout)


async def real_test_clip(tmp_path, schedule):
    files = encode_segments(tmp_path / "src", 14)
    env = Env(tmp_path / "env", record_after_ms=1500)
    env.ff = ReplayingFfmpeg(files, schedule)
    rec = service.Recorder(
        env.cfg, session=env.session, raceinfo=env.raceinfo, spawn=env.ff.spawn,
        disk_free=lambda p: 100 * GiB, apply_controls=lambda d, s: True,
        probe_camera=lambda s: ([], [], {}), ws_url=None,
        scan_interval=0.05, report_interval=0.1, event_interval=0.1)
    env.rec = rec
    task = await started(env)
    await asyncio.sleep(6.5)
    await rec.handle_message(cmd("TEST 2000 2 50"))   # skipback 2 s
    await asyncio.sleep(0.1)
    await rec.idle()
    await stop(env, task)
    clips = sorted(env.videos.glob("test_*.mp4"))
    assert len(clips) == 2, clips             # the clip and its 60 fps copy
    expected = 2.0 + 1.5 + rec.scan_interval   # skipback + record_after + scan pad
    return expected, ffprobe_duration(clips[0]), ffprobe_duration(clips[1]), env


@needs_ffmpeg
def test_test_clip_length_steady_segments(tmp_path):
    async def go():
        expected, d, d60, env = await real_test_clip(tmp_path, lambda n: n * 1.0)
        assert abs(d - expected) <= 0.3, (d, expected)
        assert abs(d60 - expected) <= 0.3, (d60, expected)
        assert len(env.session.announced) == 1
    run(go())


@needs_ffmpeg
def test_test_clip_length_bursty_segments(tmp_path):
    async def go():
        # Files appear late, in pairs every 2 s, as a bursty pipeline
        # delivers them (a file never appears before its video was captured).
        expected, d, d60, env = await real_test_clip(
            tmp_path, lambda n: (n // 2) * 2.0 + 1.0 + 0.01 * n)
        assert abs(d - expected) <= 0.3, (d, expected)
    run(go())


@pytest.mark.skipif(shutil.which("php") is None, reason="no php")
def test_raceinfo_php_test_sends_derbynets_test_replay(tmp_path):
    import subprocess
    make_db(tmp_path / "d.sqlite3", "/v")
    (tmp_path / "config-database.inc").write_text(
        "<?php\n$db = new PDO('sqlite:%s');\n?>\n" % (tmp_path / "d.sqlite3"))
    env = dict(os.environ, DERBYNET_WEBSITE_DIR=str(REPO / "website"),
               DERBYNET_CONFIG_DIR=str(tmp_path))
    php = ["php", str(Path(raceinfo_client.SCRIPT)), "test"]
    r = subprocess.run(php, env=env, capture_output=True, text=True)
    assert r.returncode == 3 and "no replay connected" in r.stderr   # nothing connected
    ri = raceinfo_client.RaceInfo(str(REPO / "website"), config_dir=str(tmp_path))
    ri.set("replay_state", "2")                       # what the recorder's report does
    ri.set("replay_last_contact", str(int(time.time())))
    ri.set("replay-skipback", "4000")
    r = subprocess.run(php, env=env, capture_output=True, text=True)
    # No trigger port in this scratch DB, so DerbyNet only queued it for
    # polling pages: the recorder never sees that, so it's a failure.
    assert r.returncode == 4 and "queued the test replay" in r.stderr, (r.returncode, r.stderr)
    assert raceinfo_rows(tmp_path / "d.sqlite3")["replay_queue"] == "TEST 4000 2 50\n"
    # With a trigger port (a stand-in ws-server that reads the message): sent.
    import socket
    import threading
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(1)
    got = []

    def accept():
        c, _ = srv.accept()
        with c:
            data = b""
            while True:
                b = c.recv(4096)
                if not b:
                    break
                data += b
            got.append(data)
    t = threading.Thread(target=accept)
    t.start()
    ri.set("_ws_trigger_port", "%d:127.0.0.1" % srv.getsockname()[1])
    ri.set("_websocket_url", "/derbynet/ws")
    r = subprocess.run(php, env=env, capture_output=True, text=True)
    t.join(5)
    srv.close()
    assert r.returncode == 0, r.stderr
    assert got and b'"cmd":"TEST 4000 2 50"' in got[0]


def test_low_fps_threshold_is_100_at_120(tmp_path):
    async def go():
        env = Env(tmp_path)
        env.rec.healthy = True
        assert env.rec.fps_threshold() == 100
        readings = await feed_bursty(env, 105, 30)     # under 110, over 100
        assert all(not r[1].startswith("low frame rate")
                   for r in readings if isinstance(r, tuple))
        env.rec.settings["fps"] = 60
        assert env.rec.fps_threshold() == 50
    run(go())


# ------------------------------------------- planning from the segment list ---

def planned_env(tmp_path, entries, appeared):
    """An index holding segments named in entries [(name, start, end)], each
    first seen at appeared[i] (the recorder's clock)."""
    env = Env(tmp_path)
    seg = env.rec.seg_dir
    seg.mkdir(parents=True, exist_ok=True)
    for (name, _, _), t in sorted(zip(entries, appeared), key=lambda x: x[1]):
        (seg / name).write_bytes(b"x")
        env.rec.index.scan(t)
    write_segment_list(seg, entries)
    return env


def test_plan_uses_the_segment_list_and_runs_no_subprocess(tmp_path, monkeypatch):
    import subprocess

    def no(*a, **k):
        raise AssertionError("_plan ran a subprocess")
    for name in ("run", "Popen", "check_output", "call"):
        monkeypatch.setattr(subprocess, name, no)
    monkeypatch.setattr(os, "system", no)
    # 1 s segments (video time 0..6); files appear at 100 + start, except two
    # that appear late in a burst.  The clock-to-video offset is 100.
    entries = [("seg%06d.ts" % i, float(i), float(i + 1)) for i in range(6)]
    appeared = [100.0, 101.0, 102.9, 103.0, 104.0, 105.6]
    env = planned_env(tmp_path, entries, appeared)
    segs, offset, length, complete = env.rec._plan(101.6, 104.5)
    assert [p.name for p in segs] == ["seg000001.ts", "seg000002.ts", "seg000003.ts",
                                      "seg000004.ts"]
    assert offset == pytest.approx(0.6) and length == pytest.approx(2.9)
    assert complete
    # Past the last closed segment: what there is, and not complete.
    segs, offset, length, complete = env.rec._plan(104.2, 107.5)
    assert [p.name for p in segs] == ["seg000004.ts", "seg000005.ts"]
    assert offset == pytest.approx(0.2) and length == pytest.approx(1.8)
    assert not complete
    # Before the buffer: starts at the oldest segment.
    segs, offset, length, _ = env.rec._plan(90.0, 101.5)
    assert segs[0].name == "seg000000.ts" and offset == 0 and length == pytest.approx(1.5)


def test_plan_ignores_pruned_entries_and_partial_lines(tmp_path):
    entries = [("seg%06d.ts" % i, float(i), float(i + 1)) for i in range(4)]
    env = planned_env(tmp_path, entries, [50.0, 51.0, 52.0, 53.0])
    (env.rec.seg_dir / "seg000000.ts").unlink()        # pruned, still listed
    env.rec.index.scan(53.5)
    with open(env.rec.seg_dir / "segments.csv", "a") as f:
        f.write("seg000004.ts,4.0")                     # a partial last line
    segs, offset, length, complete = env.rec._plan(49.0, 53.5)
    assert [p.name for p in segs] == ["seg000001.ts", "seg000002.ts", "seg000003.ts"]
    assert offset == 0 and length == pytest.approx(2.5) and complete


def test_plan_without_a_list_is_none(tmp_path):
    env = planned_env(tmp_path, [], [])
    (env.rec.seg_dir / "segments.csv").unlink()
    assert env.rec._plan(0.0, 10.0) is None


def test_fps_is_zero_when_video_time_stops(tmp_path):
    """ffmpeg 7+ keeps printing -progress when no frames come in: out_time
    stands still.  That is a full stall, 0 fps, after PROGRESS_STALE."""
    async def go():
        env = Env(tmp_path)
        now = [100.0]
        env.rec.clock = lambda: now[0]
        stream = asyncio.StreamReader()
        reader = asyncio.get_running_loop().create_task(env.rec._read_progress(stream))
        for k in range(1, 13):                      # 6 s of a healthy 120 fps
            stream.feed_data(progress_block(60 * k, 0, 0, k * 500000))
            now[0] += 0.5
            await asyncio.sleep(0)
        await asyncio.sleep(0)
        assert abs(env.rec.fps_meter.fps(now[0]) - 120) < 1
        for _ in range(10):                          # 5 s of blocks, no new frames
            stream.feed_data(progress_block(720, 0, 0, 6000000))
            now[0] += 0.5
            await asyncio.sleep(0)
        assert env.rec.fps_meter.fps(now[0]) == 0.0
        stream.feed_eof()
        await reader
    run(go())


def run_progress(argv, seconds):
    """Runs ffmpeg with -progress into a Recorder's progress reader for
    `seconds`, then returns the measured rate."""
    async def go(tmp):
        env = Env(tmp)
        proc = await asyncio.create_subprocess_exec(
            *(["ffmpeg", "-nostdin", "-progress", "pipe:1", "-nostats"] + argv),
            stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL)
        reader = asyncio.get_running_loop().create_task(env.rec._read_progress(proc.stdout))
        await asyncio.sleep(seconds)
        fps = env.rec.fps_meter.fps(env.rec.clock())
        proc.terminate()
        await proc.wait()
        await reader
        return fps
    return go


@needs_ffmpeg
def test_fps_with_a_usb_like_copied_preview_second(tmp_path):
    """-progress describes the first output, the recording; the thinned USB
    preview (a copy of every 24th JPEG) comes second and must not change the
    measured rate.  An MJPEG file read at its own rate stands in for the
    camera."""
    import subprocess
    from derbynet_replay import camera, pipeline
    cam = tmp_path / "cam.mkv"
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-f", "lavfi", "-i",
                    "testsrc2=size=320x180:rate=120", "-t", "8", "-c:v", "mjpeg",
                    "-q:v", "5", str(cam)], check=True)
    s = camera.default_settings()
    s.update(encoder="software", width=320, height=180)
    s["source"] = {"kind": "usb", "device": str(cam)}
    seg = tmp_path / "seg"
    seg.mkdir()
    argv = pipeline.ffmpeg_args(s, seg, preview_dir=tmp_path)
    i = argv.index("v4l2")              # -f v4l2 ... -framerate 120 -i dev  ->  -re -i dev
    j = argv.index("-i")
    argv = argv[:i - 1] + ["-re"] + argv[j:]
    assert argv[-13:-7] == ["-map", "0:v", "-c:v", "copy", "-bsf:v",
                            "noise=drop=mod(n\\,24)"]          # the preview, last
    fps = asyncio.run(run_progress(argv, 4.0)(tmp_path / "env"))
    assert fps is not None and abs(fps - 120) < 6, fps
    assert (tmp_path / "preview.jpg").exists()


@needs_ffmpeg
def test_fps_with_a_decoded_preview_second(tmp_path):
    """The test source's 5 fps decoded preview comes second; the rate is the
    recording's, 120."""
    from derbynet_replay import camera, pipeline
    s = camera.default_settings()
    s.update(encoder="software", width=320, height=180)
    s["source"] = {"kind": "test"}
    seg = tmp_path / "seg"
    seg.mkdir()
    argv = pipeline.ffmpeg_args(s, seg, preview_dir=tmp_path)
    fps = asyncio.run(run_progress(argv, 4.0)(tmp_path / "env"))
    assert fps is not None and abs(fps - 120) < 6, fps


@needs_ffmpeg
def test_real_ffmpeg_starts_twice_over_a_leftover_preview(tmp_path):
    """ffmpeg's image2 output refuses to overwrite preview.jpg without -y (and
    it runs with -nostdin, so it exits).  A preview.jpg left by an earlier
    process must not stop either start."""
    async def go():
        env = Env(tmp_path)
        settings = {"source": {"kind": "test"}, "encoder": "software",
                    "width": 320, "height": 180}
        (Path(env.cfg.state_dir) / "camera.json").write_text(json.dumps(settings))
        shm = Path(env.cfg.shm_dir)
        shm.mkdir(parents=True, exist_ok=True)
        (shm / "preview.jpg").write_bytes(b"stale")
        gate = Gate(auto=True)
        rec = service.Recorder(
            env.cfg, session=env.session, raceinfo=env.raceinfo,
            disk_free=lambda p: 100 * GiB, apply_controls=lambda d, s: True,
            probe_camera=lambda s: ([], [], {}), backoff_sleep=gate.sleep, ws_url=None,
            scan_interval=0.05, report_interval=0.1, event_interval=0.1)
        rec._preview_wanted_at = rec.clock()       # the setup page is open
        rec.preview_seconds = 3600
        env.rec = rec
        rec_argv = []
        real_spawn = rec.spawn

        async def spawn(argv):
            rec_argv[:] = [argv]
            return await real_spawn(argv)
        rec.spawn = spawn
        task = await started(env)
        first = rec.proc
        first_argv = rec_argv[0]
        assert rec.preview_active
        await until(lambda: (shm / "preview.jpg").read_bytes()[:2] == b"\xff\xd8",
                    what="preview written")
        rec.request_restart()                       # e.g. a mode change
        await until(lambda: rec.proc is not first and rec.healthy, timeout=10,
                    what="second start recording")
        await asyncio.sleep(1.0)
        assert rec.healthy and rec.proc.returncode is None
        assert gate.delays == []                    # no failed start
        assert all(a[:3] == ["ffmpeg", "-nostdin", "-y"] for a in [first_argv, rec_argv[0]])
        await stop(env, task)
    run(go())


def _keeps_up(argv, seg, seconds=6.0):
    """Runs ffmpeg for `seconds` of wall time; returns (wall, video end from
    segments.csv)."""
    import subprocess
    t0 = time.monotonic()
    p = subprocess.Popen(["ffmpeg", "-nostdin", "-y"] + argv, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        time.sleep(seconds)
        wall = time.monotonic() - t0
        lines = (seg / "segments.csv").read_text().splitlines()
    finally:
        p.terminate()
        p.wait()
    return wall, float(lines[-1].split(",")[2])


@needs_ffmpeg
def test_pipeline_with_preview_keeps_up_with_real_time(tmp_path):
    """The venue PC fell to ~0.45x real time when the preview wrote every
    camera frame.  With the preview present the recording must keep up:
    segments.csv's last end >= wall - 2.5 s."""
    from derbynet_replay import camera, pipeline
    s = camera.default_settings()
    s.update(encoder="software")            # 1280x720 at 120, as on race day
    s["source"] = {"kind": "test"}
    seg = tmp_path / "seg"
    seg.mkdir()
    argv = pipeline.ffmpeg_args(s, seg, preview_dir=tmp_path)
    assert argv[-1].endswith("preview.jpg")
    wall, video = _keeps_up(argv, seg)
    assert video >= wall - 2.5, (wall, video)
    assert (tmp_path / "preview.jpg").exists()


@needs_ffmpeg
def test_usb_like_pipeline_with_thinned_preview_keeps_up(tmp_path):
    import subprocess
    from derbynet_replay import camera, pipeline
    cam = tmp_path / "cam.mkv"
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-f", "lavfi", "-i",
                    "testsrc2=size=640x360:rate=120", "-t", "10", "-c:v", "mjpeg",
                    "-q:v", "5", str(cam)], check=True)
    s = camera.default_settings()
    s.update(encoder="software", width=640, height=360)
    s["source"] = {"kind": "usb", "device": str(cam)}
    seg = tmp_path / "seg"
    seg.mkdir()
    argv = pipeline.ffmpeg_args(s, seg, preview_dir=tmp_path)
    i = argv.index("v4l2")
    argv = argv[:i - 1] + ["-re"] + argv[argv.index("-i"):]
    wall, video = _keeps_up(argv, seg)
    assert video >= wall - 2.5, (wall, video)
    assert (tmp_path / "preview.jpg").exists()


def test_status_file_is_owner_only(tmp_path):
    """The report carries the camera settings, and an RTSP url can hold a
    user and password.  Only root (derbynet-replay --status under sudo) and
    the recorder read the file, so nobody else may, whatever the umask."""
    env = Env(tmp_path, source={"kind": "rtsp", "url": "rtsp://u:secret@cam/s"})
    os.makedirs(env.cfg.shm_dir)
    old = os.umask(0o022)
    try:
        env.rec._write_status({"settings": env.saved})
        env.rec._write_status({"settings": env.saved})     # replaces an existing file
    finally:
        os.umask(old)
    st = os.stat(env.rec.status_path)
    assert st.st_mode & 0o777 == 0o600, oct(st.st_mode)
    assert json.loads(env.rec.status_path.read_text())["settings"]["source"]["url"].endswith("@cam/s")
