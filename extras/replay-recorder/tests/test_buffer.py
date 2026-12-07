import os

from derbynet_replay.buffer import MARGIN, SegmentIndex


def touch(d, name, size=1):
    (d / name).write_bytes(b"x" * size)


def test_keeps_keep_plus_margin(tmp_path):
    idx = SegmentIndex(tmp_path, 30)
    for i in range(40):
        touch(tmp_path, f"seg{i:06d}.ts")
    idx.scan(0.0)
    left = sorted(p.name for p in tmp_path.glob("*.ts"))
    assert len(left) == 30 + MARGIN == 35
    assert left[0] == "seg000005.ts"


def test_incremental_scan_and_covering(tmp_path):
    idx = SegmentIndex(tmp_path, 30)
    for i in range(40):
        touch(tmp_path, f"seg{i:06d}.ts")
        idx.scan(float(i) + 1.0)   # segment i first seen at i+1
    assert len(list(tmp_path.glob("*.ts"))) == 35
    names = [p.name for p in idx.covering(20.5, 25.0)]
    assert names[0] == "seg000019.ts" and names[-1] == "seg000023.ts"
    assert names == sorted(names)


def test_restart_numbering_orders_by_time(tmp_path):
    idx = SegmentIndex(tmp_path, 3)   # keeps 8
    for i in range(100, 106):
        touch(tmp_path, f"seg{i:06d}.ts")
        idx.scan(float(i - 99))       # starts 1..6
    for i in range(3):                # ffmpeg restarted: numbering from 0
        touch(tmp_path, f"seg{i:06d}.ts")
        idx.scan(10.0 + i)
    # 9 files, keep 8: oldest by time (seg000100) pruned, new ones kept
    names = [p.name for p in idx.covering(0, 100)]
    assert names == ["seg000101.ts", "seg000102.ts", "seg000103.ts", "seg000104.ts",
                     "seg000105.ts", "seg000000.ts", "seg000001.ts", "seg000002.ts"]
    assert not (tmp_path / "seg000100.ts").exists()


def test_recreated_name_gets_new_start(tmp_path):
    idx = SegmentIndex(tmp_path, 30)
    touch(tmp_path, "seg000000.ts", 100)
    idx.scan(1.0)
    os.unlink(tmp_path / "seg000000.ts")
    touch(tmp_path, "seg000000.ts", 10)
    idx.scan(50.0)
    assert idx.covering(49.5, 50.5) == [tmp_path / "seg000000.ts"]
    assert idx.covering(0.0, 2.0) == []


def test_growing_file_keeps_start(tmp_path):
    idx = SegmentIndex(tmp_path, 30)
    touch(tmp_path, "seg000000.ts", 10)
    idx.scan(1.0)
    touch(tmp_path, "seg000000.ts", 20)   # same inode, grew
    idx.scan(2.0)
    assert idx.covering(1.0, 1.5) != []


def test_reset(tmp_path):
    idx = SegmentIndex(tmp_path, 30)
    touch(tmp_path, "seg000000.ts")
    idx.scan(1.0)
    idx.reset()
    assert list(tmp_path.glob("*.ts")) == [] and idx.covering(0, 100) == []


def test_covering_empty(tmp_path):
    assert SegmentIndex(tmp_path, 30).covering(0, 1) == []


def test_ordered(tmp_path):
    idx = SegmentIndex(tmp_path, 30)
    touch(tmp_path, "seg000001.ts")
    idx.scan(1.0)
    touch(tmp_path, "seg000000.ts")
    idx.scan(2.0)
    assert idx.ordered() == [(tmp_path / "seg000001.ts", 1.0), (tmp_path / "seg000000.ts", 2.0)]


def test_read_list_and_reset_clears_it(tmp_path):
    idx = SegmentIndex(tmp_path, 30)
    (tmp_path / "segments.csv").write_text(
        "seg000000.ts,0.000000,1.008333\nseg000001.ts,1.008333,2.008333\n"
        "junk\nseg000002.ts,2.0\nseg000003.ts,x,y\n../etc.ts,0,1\n")
    assert idx.read_list() == {"seg000000.ts": (0.0, 1.008333),
                               "seg000001.ts": (1.008333, 2.008333)}
    (tmp_path / "segments.csv.tmp").write_text("x")
    idx.reset()
    assert not (tmp_path / "segments.csv").exists()
    assert not (tmp_path / "segments.csv.tmp").exists()
    assert idx.read_list() == {}
