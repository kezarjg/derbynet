from derbynet_replay.buffer import SegmentIndex


def test_keeps_30_of_40(tmp_path):
    idx = SegmentIndex(tmp_path, 30)
    for i in range(40):
        (tmp_path / f"seg{i:06d}.ts").write_bytes(b"x")
    idx.scan(0.0)
    left = sorted(p.name for p in tmp_path.glob("*.ts"))
    assert len(left) == 30
    assert left[0] == "seg000010.ts"


def test_incremental_scan_and_covering(tmp_path):
    idx = SegmentIndex(tmp_path, 30)
    for i in range(40):
        (tmp_path / f"seg{i:06d}.ts").write_bytes(b"x")
        idx.scan(float(i) + 1.0)   # segment i first seen at i+1
    assert len(list(tmp_path.glob("*.ts"))) == 30
    # seg i spans [i+1, i+2) ; but the segment that is newest is still open
    cov = idx.covering(20.5, 25.0)
    names = [p.name for p in cov]
    assert names == sorted(names)
    assert names[0] == "seg000019.ts" and names[-1] == "seg000023.ts"


def test_covering_empty(tmp_path):
    assert SegmentIndex(tmp_path, 30).covering(0, 1) == []
