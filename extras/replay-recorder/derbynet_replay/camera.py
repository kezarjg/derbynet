"""Camera helpers: settings file, device discovery, v4l2-ctl wrappers."""
import copy
import glob
import json
import os
import re
import subprocess

BY_ID_DIR = "/dev/v4l/by-id"
DEFAULT_DEVICE = ("/dev/v4l/by-id/usb-Global_Shutter_Camera_Global_Shutter_Camera_"
                  "2605160001-video-index0")
MAX_EXPOSURE = 83  # 100 us units: 1/120 s

_DEFAULTS = {
    "source": {"kind": "usb", "device": DEFAULT_DEVICE},
    "width": 1280, "height": 720, "fps": 120,
    "exposure": 20, "gain": 128, "white_balance": "auto", "mains_hz": 60,
    "buffer_seconds": 30,
    "latency_ms": 0,
    "encoder": "vaapi",   # "software" = libx264 ultrafast; "copy" for RTSP
}


def default_settings() -> dict:
    return copy.deepcopy(_DEFAULTS)


def _settings_path(state_dir) -> str:
    return os.path.join(str(state_dir), "camera.json")


def load_settings(state_dir) -> dict:
    """Saved settings merged over the defaults; unreadable file -> defaults."""
    s = default_settings()
    try:
        with open(_settings_path(state_dir)) as f:
            saved = json.load(f)
    except (OSError, ValueError):
        return s
    if isinstance(saved, dict):
        if isinstance(saved.get("source"), dict):
            s["source"].update(saved.pop("source"))
        s.update(saved)
    return s


def save_settings(state_dir, settings: dict) -> None:
    os.makedirs(str(state_dir), exist_ok=True)
    path = _settings_path(state_dir)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(settings, f, indent=2)
    os.replace(tmp, path)


def list_usb() -> list:
    return [{"device": p, "name": os.path.basename(p)[:-len("-video-index0")]}
            for p in sorted(glob.glob(os.path.join(BY_ID_DIR, "*-video-index0")))]


def formats_from_text(text: str) -> list:
    """Parse `v4l2-ctl --list-formats-ext` into
    [{"format","width","height","fps":[...]}]."""
    out, fmt, cur = [], None, None
    for line in text.splitlines():
        m = re.match(r"\s*\[\d+\]:\s*'(\w+)'", line)
        if m:
            fmt, cur = m.group(1), None
            continue
        m = re.match(r"\s*Size: Discrete (\d+)x(\d+)", line)
        if m and fmt:
            cur = {"format": fmt, "width": int(m.group(1)),
                   "height": int(m.group(2)), "fps": []}
            out.append(cur)
            continue
        m = re.match(r"\s*Interval: Discrete [\d.]+s \(([\d.]+) fps\)", line)
        if m and cur is not None:
            f = float(m.group(1))
            cur["fps"].append(int(f) if f == int(f) else f)
    return out


def controls_from_text(text: str) -> dict:
    """Parse `v4l2-ctl -l` into {name: {"type","min","max","step","default","value",...}}."""
    out = {}
    for line in text.splitlines():
        m = re.match(r"\s*(\w+)\s+0x[0-9a-f]+\s+\((\w+)\)\s*:\s*(.*)$", line)
        if not m:
            continue
        name, typ, rest = m.groups()
        c = {"type": typ}
        for k, v in re.findall(r"(\w+)=(-?\d+)", rest):
            c[k] = int(v)
        fm = re.search(r"flags=(\S+)", rest)
        if fm:
            c["flags"] = fm.group(1)
        out[name] = c
    return out


def _run_text(args) -> str:
    r = subprocess.run(args, capture_output=True, text=True, timeout=10)
    return r.stdout


def formats(device) -> list:
    return formats_from_text(_run_text(["v4l2-ctl", "-d", str(device), "--list-formats-ext"]))


def controls(device) -> dict:
    return controls_from_text(_run_text(["v4l2-ctl", "-d", str(device), "-l"]))


def control_args(device, settings: dict) -> list:
    """The v4l2-ctl argument list for a settings dict (pure; no camera needed)."""
    exposure = max(1, min(int(settings["exposure"]), MAX_EXPOSURE))
    ctrls = [
        "power_line_frequency=%d" % (1 if int(settings["mains_hz"]) == 50 else 2),
        "auto_exposure=1",
        "exposure_time_absolute=%d" % exposure,
        "gain=%d" % int(settings["gain"]),
    ]
    wb = settings.get("white_balance", "auto")
    if wb == "auto":
        ctrls.append("white_balance_automatic=1")
    else:
        ctrls += ["white_balance_automatic=0", "white_balance_temperature=%d" % int(wb)]
    return ["v4l2-ctl", "-d", str(device), "-c", ",".join(ctrls)]


def apply_controls(device, settings: dict) -> bool:
    """Run v4l2-ctl; returns True on success.  Never raises for a missing tool."""
    try:
        r = subprocess.run(control_args(device, settings), capture_output=True,
                           text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return False
    return r.returncode == 0
