import json
import shutil
import subprocess
from pathlib import Path

import pytest

from derbynet_replay import cutter, pipeline, camera

needs_ffmpeg = pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="no ffmpeg")


def test_window_with_race_start():
    assert cutter.window(10.0, 14.0, 4000, 1000, 30) == (9.5, 15.0)


def test_window_without_race_start():
    assert cutter.window(None, 14.0, 4000, 1000, 30) == (10.0, 15.0)


def test_window_stale_race_start():
    assert cutter.window(-30.0, 14.0, 4000, 1000, 30) == (10.0, 15.0)


def test_window_cap():
    s, e = cutter.window(None, 100.0, 60000, 1000, 30)
    assert e == 101.0 and e - s == 30


def ffprobe(path, *args):
    return subprocess.run(["ffprobe", "-v", "error", *args, str(path)],
                          capture_output=True, text=True, check=True).stdout


def make_segments(d, n, w=320, h=180, rate=120):
    """Encode n 1-second segments the way the recorder does (software settings)."""
    s = camera.default_settings()
    s.update(encoder="software", width=w, height=h)
    s["source"] = {"kind": "test"}
    args = ["ffmpeg", "-y"] + pipeline.ffmpeg_args(s, str(d), duration=n)
    subprocess.run(args, check=True, capture_output=True)
    segs = sorted(Path(d).glob("seg*.ts"))
    return segs


@pytest.fixture(scope="module")
def segs(tmp_path_factory):
    if shutil.which("ffmpeg") is None:
        pytest.skip("no ffmpeg")
    d = tmp_path_factory.mktemp("segs")
    return make_segments(d, 3)


@needs_ffmpeg
def test_cut(segs, tmp_path):
    out = tmp_path / "clip.mp4"
    cutter.cut(segs, out)
    dur = float(ffprobe(out, "-show_entries", "format=duration", "-of", "csv=p=0"))
    assert abs(dur - 3.0) < 0.1


@needs_ffmpeg
def test_cut_survives_pruning(segs, tmp_path, monkeypatch):
    work = tmp_path / "buf"
    work.mkdir()
    copies = []
    for s in segs:
        c = work / s.name
        shutil.copy(s, c)
        copies.append(c)
    real_run = cutter._run

    def run_after_delete(args):
        for c in copies:          # the buffer prunes everything mid-cut
            c.unlink()
        return real_run(args)
    monkeypatch.setattr(cutter, "_run", run_after_delete)
    out = tmp_path / "clip.mp4"
    cutter.cut(copies, out)
    dur = float(ffprobe(out, "-show_entries", "format=duration", "-of", "csv=p=0"))
    assert abs(dur - 3.0) < 0.1


@needs_ffmpeg
def test_cut_failure(tmp_path):
    with pytest.raises(cutter.CutError):
        cutter.cut([tmp_path / "missing.ts"], tmp_path / "o.mp4")
    with pytest.raises(cutter.CutError):
        cutter.cut([], tmp_path / "o.mp4")


def framemd5(path):
    out = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-map", "0:v:0",
                          "-f", "framemd5", "-"], capture_output=True, text=True, check=True).stdout
    return [l.split(",")[-1].strip() for l in out.splitlines() if l and not l.startswith("#")]


@needs_ffmpeg
def test_half_rate(segs, tmp_path):
    full = tmp_path / "full.mp4"
    cutter.cut(segs[:2], full)
    half = cutter.half_rate(full)
    assert half.name == "full_60fps.mp4"
    a, b = framemd5(full), framemd5(half)
    assert len(a) == 240 and len(b) == 120
    for i, m in enumerate(b):
        assert m == a[2 * i], i


@needs_ffmpeg
def test_half_rate_failure(tmp_path):
    bad = tmp_path / "bad.mp4"
    bad.write_bytes(b"not a video")
    with pytest.raises(cutter.CutError):
        cutter.half_rate(bad)


@needs_ffmpeg
def test_segment_duration(segs):
    assert abs(cutter.segment_duration(segs[0]) - 1.0) < 0.02


def test_segment_duration_failure(tmp_path):
    bad = tmp_path / "bad.ts"
    bad.write_bytes(b"not video")
    with pytest.raises(cutter.CutError):
        cutter.segment_duration(bad)


@needs_ffmpeg
@pytest.mark.parametrize("start,duration", [(0.6, 1.9), (0.3, 2.2), (0.0, 1.5), (1.1, 1.0)])
def test_cut_trimmed(segs, tmp_path, start, duration):
    """Starts at the keyframe at or before start (keyframes every 0.25 s), so
    the clip is duration plus at most 0.25 s, and every frame decodes."""
    out = tmp_path / "clip.mp4"
    cutter.cut(segs, out, start=start, duration=duration)
    dur = float(ffprobe(out, "-show_entries", "format=duration", "-of", "csv=p=0"))
    assert duration - 0.02 <= dur <= duration + 0.27, dur
    first = ffprobe(out, "-select_streams", "v", "-show_entries", "packet=flags",
                    "-of", "csv=p=0", "-read_intervals", "%+#1").splitlines()[0]
    assert first.startswith("K")
    pkts = ffprobe(out, "-count_packets", "-show_entries", "stream=nb_read_packets",
                   "-of", "csv=p=0").strip()
    frames = ffprobe(out, "-count_frames", "-show_entries", "stream=nb_read_frames",
                     "-of", "csv=p=0").strip()
    assert pkts == frames
    half = cutter.half_rate(out)
    assert abs(float(ffprobe(half, "-show_entries", "format=duration", "-of", "csv=p=0"))
               - dur) < 0.05
