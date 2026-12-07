"""Cuts clips out of the segment buffer and makes the 60 fps copy."""
import os
import shutil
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


def _stage(segments, tmp: Path) -> list:
    """Hard-link (or copy) segments into tmp so pruning can't remove them."""
    staged = []
    for i, s in enumerate(segments):
        dst = tmp / ("%06d.ts" % i)
        try:
            os.link(s, dst)
        except OSError:
            try:
                shutil.copyfile(s, dst)
            except OSError as e:
                raise CutError("cannot stage %s: %s" % (s, e))
        staged.append(dst)
    return staged


def segment_duration(path) -> float:
    """Length of one buffer segment, in seconds (ffprobe)."""
    try:
        r = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                            "-of", "csv=p=0", str(path)],
                           capture_output=True, text=True, timeout=10)
        return float(r.stdout.strip())
    except (OSError, subprocess.SubprocessError, ValueError) as e:
        raise CutError("cannot read the length of %s: %s" % (path, e))


def cut(segments, out, start=0.0, duration=None) -> None:
    """Concatenate segments into a normal-speed MP4 by stream copy.  The
    segments are linked into a private temp dir first, so concurrent pruning
    of the buffer cannot break the cut.

    With start and/or duration (seconds into the joined segments), the clip
    is trimmed: it begins at the keyframe at or before start (at most one
    GOP, 0.25 s, early) and lasts duration from start."""
    segments = list(segments)
    if not segments:
        raise CutError("no segments to cut")
    out = Path(out)
    trim = (start and start > 0) or duration is not None
    with tempfile.TemporaryDirectory(prefix="cut-", dir=Path(segments[0]).parent) as t:
        tmp = Path(t)
        staged = _stage(segments, tmp)
        listfile = tmp / "list.txt"
        listfile.write_text("".join("file '%s'\n" % str(p).replace("'", "'\\''")
                                    for p in staged))
        joined = tmp / "joined.mp4" if trim else out
        _run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "concat",
              "-safe", "0", "-i", str(listfile), "-c", "copy", "-movflags", "+faststart",
              str(joined)])
        if trim:
            # Seeking a stream copy on the input side starts at a keyframe;
            # make_zero puts that keyframe at 0, so no edit list is needed.
            args = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y"]
            if start and start > 0:
                args += ["-ss", "%.3f" % start]
            args += ["-i", str(joined)]
            if duration is not None:
                args += ["-t", "%.3f" % duration]
            _run(args + ["-c", "copy", "-avoid_negative_ts", "make_zero",
                         "-movflags", "+faststart", str(out)])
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
