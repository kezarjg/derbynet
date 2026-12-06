"""Index of the 1 s MPEG-TS segments ffmpeg writes into the tmpfs buffer."""
import threading
from pathlib import Path

SEGMENT_SECONDS = 1.0


class SegmentIndex:
    """Remembers when each segment file was first seen (the caller's clock) and
    deletes the oldest ones beyond keep_seconds (one segment per second)."""

    def __init__(self, seg_dir, keep_seconds):
        self.dir = Path(seg_dir)
        self.keep = max(1, int(keep_seconds))
        self._starts = {}      # Path -> start time
        self._lock = threading.Lock()

    def scan(self, now: float) -> None:
        with self._lock:
            present = sorted(self.dir.glob("seg*.ts"))
            for p in present:
                self._starts.setdefault(p, now)
            for p in present[:-self.keep]:
                self._starts.pop(p, None)
                try:
                    p.unlink()
                except OSError:
                    pass
            for p in [p for p in self._starts if not p.exists()]:
                del self._starts[p]

    def covering(self, start: float, end: float) -> list:
        """Segments overlapping [start, end), in order.  A segment spans from
        its start to the next segment's start (the newest, 1 s)."""
        with self._lock:
            items = sorted(self._starts.items())
        out = []
        for i, (p, s) in enumerate(items):
            e = items[i + 1][1] if i + 1 < len(items) else s + SEGMENT_SECONDS
            if s < end and e > start:
                out.append(p)
        return out
