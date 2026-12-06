"""Recorder configuration, read from an INI file (/etc/derbynet-replay.conf)."""
import configparser
from dataclasses import dataclass

DEFAULT_PATH = "/etc/derbynet-replay.conf"


@dataclass
class Config:
    server_url: str = "http://localhost/derbynet"
    timer_user: str = "Timer"
    timer_password: str = ""
    website_dir: str = "/var/www/html/derbynet"
    state_dir: str = "/var/lib/derbynet-replay"
    shm_dir: str = "/dev/shm/derbynet-replay"
    config_dir: str = ""          # DerbyNet's config dir; "" = <website_dir>/local
    ws_url: str = "ws://127.0.0.1:8010/derbynet/ws"
    ws_trigger: str = "8020:127.0.0.1"   # written to RaceInfo _ws_trigger_port
    php: str = "php"


def load(path: str = DEFAULT_PATH) -> Config:
    """Load the config; a missing file or key yields the default.  Keys may be
    in any section (or none)."""
    cp = configparser.ConfigParser(interpolation=None)
    try:
        with open(path) as f:
            text = f.read()
    except OSError:
        return Config()
    if not text.lstrip().startswith("["):
        text = "[replay]\n" + text
    cp.read_string(text)
    values = {}
    for section in cp.sections():
        values.update(cp[section])
    cfg = Config()
    for name in cfg.__dataclass_fields__:
        if name in values:
            setattr(cfg, name, values[name].strip())
    return cfg
