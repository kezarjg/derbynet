from pathlib import Path

from derbynet_replay import camera

FIX = Path(__file__).parent / "fixtures"


def test_formats_fixture():
    f = camera.formats_from_text((FIX / "elp-formats.txt").read_text())
    assert {"format": "MJPG", "width": 1280, "height": 720} == {
        k: v for k, v in next(x for x in f if x["format"] == "MJPG" and x["width"] == 1280 and x["height"] == 720).items()
        if k != "fps"}
    m = next(x for x in f if x["format"] == "MJPG" and x["width"] == 1280 and x["height"] == 720)
    assert 120 in m["fps"] and 200 in m["fps"]
    assert any(x["format"] == "YUYV" for x in f)


def test_controls_fixture():
    c = camera.controls_from_text((FIX / "elp-controls.txt").read_text())
    e = c["exposure_time_absolute"]
    assert (e["min"], e["max"], e["value"]) == (1, 10000, 20)
    g = c["gain"]
    assert (g["min"], g["max"], g["value"]) == (0, 190, 128)
    p = c["power_line_frequency"]
    assert p["type"] == "menu" and p["value"] == 2 and p["max"] == 2
    assert c["white_balance_automatic"]["value"] == 1


def test_settings_roundtrip(tmp_path):
    d = camera.load_settings(str(tmp_path))
    assert d["width"] == 1280 and d["fps"] == 120 and d["encoder"] == "vaapi"
    assert d["buffer_seconds"] == 30 and d["source"]["kind"] == "usb"
    d["exposure"] = 33
    camera.save_settings(str(tmp_path), d)
    assert camera.load_settings(str(tmp_path))["exposure"] == 33


def test_settings_partial_file_merges_defaults(tmp_path):
    (tmp_path / "camera.json").write_text('{"gain": 5}')
    d = camera.load_settings(str(tmp_path))
    assert d["gain"] == 5 and d["fps"] == 120


def test_control_args():
    a = camera.control_args("/dev/x", {"exposure": 20, "gain": 128, "mains_hz": 60,
                                       "white_balance": "auto"})
    assert a[:3] == ["v4l2-ctl", "-d", "/dev/x"]
    j = ",".join(a[3:])
    assert "power_line_frequency=2" in j
    assert "auto_exposure=1" in j
    assert "exposure_time_absolute=20" in j
    assert "gain=128" in j
    assert "white_balance_automatic=1" in j


def test_control_args_clamp_and_50hz():
    a = camera.control_args("/dev/x", {"exposure": 500, "gain": 1, "mains_hz": 50,
                                       "white_balance": 4000})
    j = ",".join(a)
    assert "exposure_time_absolute=83" in j
    assert "power_line_frequency=1" in j
    assert "white_balance_automatic=0" in j and "white_balance_temperature=4000" in j


def test_apply_controls_runs_list(monkeypatch):
    calls = []
    monkeypatch.setattr(camera.subprocess, "run",
                        lambda args, **kw: calls.append((args, kw)) or type("R", (), {"returncode": 0})())
    camera.apply_controls("/dev/x", camera.default_settings())
    assert isinstance(calls[0][0], list) and not calls[0][1].get("shell")


def test_list_usb(tmp_path, monkeypatch):
    (tmp_path / "usb-A-video-index0").touch()
    (tmp_path / "usb-A-video-index1").touch()
    monkeypatch.setattr(camera, "BY_ID_DIR", str(tmp_path))
    r = camera.list_usb()
    assert [x["device"] for x in r] == [str(tmp_path / "usb-A-video-index0")]
