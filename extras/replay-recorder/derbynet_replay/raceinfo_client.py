"""Reads and writes RaceInfo in DerbyNet's active event database, through
raceinfo.php (so it works for any database type DerbyNet supports)."""
import os
import subprocess
from pathlib import Path

SCRIPT = str(Path(__file__).resolve().parent.parent / "raceinfo.php")
TIMEOUT = 15


class RaceInfoError(Exception):
    pass


def config_database_path(website_dir, config_dir="") -> Path:
    """The config-database.inc that names the active event database."""
    base = config_dir if config_dir else os.path.join(str(website_dir), "local")
    return Path(base) / "config-database.inc"


def event_signature(path):
    """(mtime_ns, contents) of config-database.inc, or None if unreadable.  A
    change means the coordinator switched (or re-set-up) the event database."""
    try:
        st = os.stat(path)
        with open(path, "rb") as f:
            return (st.st_mtime_ns, f.read())
    except OSError:
        return None


class RaceInfo:
    def __init__(self, website_dir, config_dir="", php="php", script=SCRIPT):
        self.website_dir = str(website_dir)
        self.config_dir = str(config_dir or "")
        self.php = php
        self.script = script

    def _run(self, *args):
        env = dict(os.environ, DERBYNET_WEBSITE_DIR=self.website_dir)
        if self.config_dir:
            env["DERBYNET_CONFIG_DIR"] = self.config_dir
        else:
            env.pop("DERBYNET_CONFIG_DIR", None)
        try:
            return subprocess.run([self.php, self.script, *args], capture_output=True,
                                  text=True, timeout=TIMEOUT, env=env,
                                  stdin=subprocess.DEVNULL)
        except (OSError, subprocess.SubprocessError) as e:
            raise RaceInfoError("raceinfo.php %s: %s" % (args[0], e))

    def get(self, key):
        """The value, or None if the key isn't set."""
        r = self._run("get", key)
        if r.returncode == 0:
            return r.stdout
        if r.returncode == 1:
            return None
        raise RaceInfoError("raceinfo.php get %s failed: %s" % (key, r.stderr.strip()))

    def set(self, key, value):
        r = self._run("set", key, str(value))
        if r.returncode != 0:
            raise RaceInfoError("raceinfo.php set %s failed: %s" % (key, r.stderr.strip()))

    def delete(self, key):
        r = self._run("delete", key)
        if r.returncode != 0:
            raise RaceInfoError("raceinfo.php delete %s failed: %s" % (key, r.stderr.strip()))
