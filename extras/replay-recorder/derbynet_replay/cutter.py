"""Cuts clips out of the segment buffer and makes the 60 fps copy."""
import os
import subprocess
import tempfile
from pathlib import Path

PRE_ROLL = 0.5  # seconds before RACE_STARTS

# Drop every other frame, parity measured from the first packet.  The backslash
# before the comma is part of the filter string.
HALF_RATE_BSF = r"noise=drop=mod(round((pts-startpts)*tb*120)\,2)"


class CutError(Exception):
    pass


def window(race_start, replay_at: float, skipback_ms: int, record_after_ms: int,
           buffer_seconds: int) -> tuple:
    """(start, end) of the clip, in seconds on the recorder's clock."""
    end = replay_at + record_after_ms / 1000.0
    if race_start is not None and race_start >= replay_at - buffer_seconds:
        start = race_start - PRE_ROLL
    else:
        start = replay_at - skipback_ms / 1000.0
    start = max(start, end - buffer_seconds)
    return (start, end)


def _run(args):
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError) as e:
        raise CutError("%s: %s" % (args[0], e))
    if r.returncode != 0:
        raise CutError("ffmpeg failed (%d): %s" % (r.returncode, r.stderr[-500:]))


def cut(segments, out) -> None:
    """Concatenate segments into a normal-speed MP4 by stream copy."""
    segments = list(segments)
    if not segments:
        raise CutError("no segments to cut")
    out = Path(out)
    fd, listfile = tempfile.mkstemp(suffix=".txt", prefix="concat-")
    try:
        with os.fdopen(fd, "w") as f:
            for s in segments:
                p = str(Path(s).resolve()).replace("'", "'\\''")
                f.write("file '%s'\n" % p)
        _run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "concat",
              "-safe", "0", "-i", listfile, "-c", "copy", "-movflags", "+faststart",
              str(out)])
    finally:
        os.unlink(listfile)
    if not out.exists() or out.stat().st_size == 0:
        raise CutError("cut produced no output")


def half_rate(clip) -> Path:
    """Write <stem>_60fps.mp4 next to clip, dropping every other frame."""
    clip = Path(clip)
    out = clip.with_name(clip.stem + "_60fps.mp4")
    _run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", str(clip),
          "-c", "copy", "-bsf:v", HALF_RATE_BSF, "-video_track_timescale", "120",
          "-movflags", "+faststart", str(out)])
    if not out.exists() or out.stat().st_size == 0:
        raise CutError("half_rate produced no output")
    return out
