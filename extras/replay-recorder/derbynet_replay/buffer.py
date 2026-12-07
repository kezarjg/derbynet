"""Index of the 1 s MPEG-TS segments ffmpeg writes into the tmpfs buffer."""
import re
import threading
from pathlib import Path

SEGMENT_SECONDS = 1.0
LIST_NAME = "segments.csv"   # ffmpeg's -segment_list (see pipeline.py)
MARGIN = 5  # extra segments kept so a cut capped at buffer_seconds survives pruning


class SegmentIndex:
    """Remembers when each segment file was first seen (the caller's clock).

    Segments are ordered, pruned and covered by that recorded start time, never
    by file name: ffmpeg's segment muxer restarts numbering at seg000000 every
    time it starts.  A file whose name is reused (different inode, or smaller
    size / older mtime than before) is treated as a new segment.  The caller
    should still call reset() whenever it (re)starts ffmpeg, to wipe leftovers.

    Keeps keep_seconds + MARGIN segments (one per second)."""

    def __init__(self, seg_dir, keep_seconds):
        self.dir = Path(seg_dir)
        self.keep = max(1, int(keep_seconds)) + MARGIN
        self._entries = {}      # Path -> (start, ino, size, mtime_ns)
        self._lock = threading.Lock()

    def reset(self) -> None:
        """Forget everything and delete the directory's segment files."""
        with self._lock:
            self._entries.clear()
            for p in list(self.dir.glob("seg*.ts")) + [self.dir / LIST_NAME,
                                                       self.dir / (LIST_NAME + ".tmp")]:
                try:
                    p.unlink()
                except OSError:
                    pass

    def read_list(self) -> dict:
        """{name: (start, end)} in video seconds, for the segments ffmpeg has
        closed, from its segment list.  Lines that don't parse (a partial
        line, if the list is ever read mid-write) are skipped; a missing list
        is empty.  Entries may name segments already pruned."""
        try:
            text = (self.dir / LIST_NAME).read_text(errors="replace")
        except OSError:
            return {}
        out = {}
        for line in text.splitlines():
            parts = line.strip().split(",")
            if len(parts) != 3 or not re.fullmatch(r"seg\d+\.ts", parts[0]):
                continue
            try:
                start, end = float(parts[1]), float(parts[2])
            except ValueError:
                continue
            if end > start:
                out[parts[0]] = (start, end)
        return out

    def scan(self, now: float) -> None:
        with self._lock:
            seen = set()
            for p in self.dir.glob("seg*.ts"):
                try:
                    st = p.stat()
                except OSError:
                    continue
                seen.add(p)
                old = self._entries.get(p)
                if (old is None or old[1] != st.st_ino or st.st_size < old[2]
                        or st.st_mtime_ns < old[3]):
                    self._entries[p] = (now, st.st_ino, st.st_size, st.st_mtime_ns)
                else:
                    self._entries[p] = (old[0], st.st_ino, st.st_size, st.st_mtime_ns)
            for p in [p for p in self._entries if p not in seen]:
                del self._entries[p]
            for p, _ in self._ordered()[:-self.keep]:
                del self._entries[p]
                try:
                    p.unlink()
                except OSError:
                    pass

    def _ordered(self):
        return sorted(((p, e[0]) for p, e in self._entries.items()),
                      key=lambda x: (x[1], x[0].name))

    def ordered(self) -> list:
        """[(path, start)] for every segment, in time order."""
        with self._lock:
            return self._ordered()

    def covering(self, start: float, end: float) -> list:
        """Segments overlapping [start, end), in time order.  A segment spans
        from its start to the next segment's start (the newest, 1 s)."""
        with self._lock:
            items = self._ordered()
        out = []
        for i, (p, s) in enumerate(items):
            e = items[i + 1][1] if i + 1 < len(items) else s + SEGMENT_SECONDS
            if s < end and e > start:
                out.append(p)
        return out
