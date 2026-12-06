from pathlib import Path

from derbynet_replay import config

SAMPLE = Path(__file__).resolve().parent.parent / "derbynet-replay.conf.sample"


def test_sample_lists_every_field_and_parses_to_the_defaults():
    text = SAMPLE.read_text()
    keys = {line.split("=")[0].strip() for line in text.splitlines()
            if "=" in line and not line.lstrip().startswith("#")}
    assert keys == set(config.Config.__dataclass_fields__)
    cfg = config.load(str(SAMPLE))
    assert cfg.timer_password == "CHANGE-ME"          # the placeholder derbynet-replay-ctl refuses
    assert cfg.server_url == "http://localhost/derbynet"
    assert cfg.website_dir == "/var/www/html/derbynet"
    assert cfg.config_dir == "/var/www/html/derbynet/local"
    assert cfg.ws_trigger == "8020:127.0.0.1"
    assert cfg.ws_url == "ws://127.0.0.1:8010/derbynet/ws"
