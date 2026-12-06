"""The recorder's HTTP session with DerbyNet, logged in with the Timer role.

Every call is blocking (urllib) with a timeout; the service runs them in a
thread.  Failures raise ServerError (NotAuthorized when the session has lapsed,
so the caller can log in again)."""
import http.cookiejar
import json
import urllib.error
import urllib.parse
import urllib.request

TIMEOUT = 5.0


class ServerError(Exception):
    pass


class NotAuthorized(ServerError):
    pass


class Session:
    def __init__(self, base_url, user="Timer", password="", timeout=TIMEOUT):
        self.url = base_url.rstrip("/") + "/action.php"
        self.user = user
        self.password = password
        self.timeout = timeout
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar))

    def _post(self, params) -> dict:
        data = urllib.parse.urlencode(params).encode()
        req = urllib.request.Request(self.url, data=data,
                                     headers={"Accept": "application/json"})
        try:
            with self.opener.open(req, timeout=self.timeout) as r:
                body = r.read()
        except (urllib.error.URLError, OSError, ValueError) as e:
            raise ServerError("%s: %s" % (params.get("action"), e))
        try:
            j = json.loads(body)
        except ValueError:
            raise ServerError("%s: not JSON: %r" % (params.get("action"), body[:200]))
        if not isinstance(j, dict):
            raise ServerError("%s: unexpected response" % params.get("action"))
        outcome = j.get("outcome") or {}
        if outcome.get("code") == "notauthorized":
            raise NotAuthorized("%s: not authorized" % params.get("action"))
        if outcome.get("summary") != "success":
            raise ServerError("%s: %s %s" % (params.get("action"), outcome.get("code"),
                                             outcome.get("description")))
        return j

    def login(self) -> None:
        try:
            self._post({"action": "role.login", "name": self.user,
                        "password": self.password})
        except NotAuthorized as e:
            raise ServerError(str(e))

    def report(self, report: dict) -> dict:
        """Sends the status report; returns record_after_ms, skipback_ms and
        preview_wanted."""
        j = self._post({"action": "replay.recorder-report", "report": json.dumps(report)})
        return {"record_after_ms": j.get("record_after_ms"),
                "skipback_ms": j.get("skipback_ms"),
                "preview_wanted": bool(j.get("preview_wanted"))}

    def announce(self, file, heat, fps, duration_ms) -> dict:
        """Tells DerbyNet about a new clip; it sends PLAY_CLIP to the displays.
        Returns {"url", "sent"}; sent is false if no replay was connected."""
        j = self._post({"action": "replay.clip", "file": file, "heat": heat,
                        "fps": fps, "duration_ms": int(duration_ms)})
        return {"url": j.get("url"), "sent": bool(j.get("sent"))}
