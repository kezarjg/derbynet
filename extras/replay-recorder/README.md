# DerbyNet replay recorder

An add-on for the DerbyNet server machine. It keeps a rolling buffer of the
finish-line camera, cuts a clip for each heat into DerbyNet's
`video-directory`, and runs the WebSocket service that tells browsers to play
it. Design: `docs/superpowers/specs/2026-11-27-replay-recorder-design.md`.

## Pieces

| Piece | Installed as |
|---|---|
| Recorder (Python, `derbynet_replay/`) | `/usr/share/derbynet-replay/derbynet-replay`, also linked as `/usr/bin/derbynet-replay` |
| WebSocket service (`../websocket/ws-server.js`, Node + `ws`) | `/usr/share/derbynet-replay/ws-server.js` |
| RaceInfo helper | `/usr/share/derbynet-replay/raceinfo.php` |
| systemd units | `derbynet-replay.service`, `derbynet-replay-ws.service` |
| nginx forwarding | `/etc/nginx/derbynet/replay-websocket.snippet`, included from `sites-available/default` |
| Control script | `/usr/bin/derbynet-replay-ctl` |
| Config sample | `/usr/share/derbynet-replay/derbynet-replay.conf.sample` |

The WebSocket service listens on `127.0.0.1` only: port 8010 for browsers
(through nginx, at `/derbynet/ws`) and 8020 for DerbyNet's PHP. Nothing new is
exposed to the network. It works on Debian 13's Node 20 and `node-ws`
(`NODE_PATH=/usr/share/nodejs`).

## Install

On the venue PC the package arrives with the server:
`sudo derby-update --with-replay` (after that, every `derby-update` keeps it
current), or `sudo apt-get install ./derbynet-replay-venue.deb`.

The package does **not** create `/etc/derbynet-replay.conf`, and it leaves
both services stopped. That file holds the Timer role's password, so an admin
creates it deliberately:

```
sudo install -m 0640 -o root -g derbynet-replay \
    /usr/share/derbynet-replay/derbynet-replay.conf.sample /etc/derbynet-replay.conf
sudoedit /etc/derbynet-replay.conf      # set timer_password
sudo derbynet-replay-ctl enable
```

`derbynet-replay-ctl enable` refuses, with these same instructions, while the
file is missing or `timer_password` is still the placeholder `CHANGE-ME`.
(`derbynet-replay.service` also has `ConditionPathExists=/etc/derbynet-replay.conf`,
so it can't start without the file.) The sample lists every setting with the
venue defaults.

The postinst:

- creates the system user `derbynet-replay` (groups `video`, `render` and
  `www-data`) and `/var/lib/derbynet-replay`
- links `/usr/bin/derbynet-replay`
- adds `include derbynet/replay-websocket.snippet; # derbynet-replay` before
  `location / {` in `/etc/nginx/sites-available/default` if it isn't there,
  then runs `nginx -t` and `nginx -s reload`. If `nginx -t` fails, it removes
  the include again, leaves nginx as it was, and fails with a message.
- tightens an existing `/etc/derbynet-replay.conf` to `0640 root:derbynet-replay`

Removing the package runs `derbynet-replay-ctl disable`, takes the include
line out (only the line carrying the `# derbynet-replay` marker) and reloads
nginx. An upgrade changes none of that.

## `derbynet-replay-ctl`

Run it with `sudo`.

| Command | What it does |
|---|---|
| `status` | systemd state of both units and the recorder's last report (`derbynet-replay --status`). Exits non-zero unless both are active and a report exists. |
| `enable` | Checks the config, runs `systemctl enable --now` for both units, confirms they are active, and only then writes the RaceInfo keys `_websocket_url`, `_ws_trigger_port` and `replay-clip-mode`. If a unit isn't running or the keys can't be written, it clears the keys and exits non-zero. |
| `disable` | Stops and disables both units, then deletes those three RaceInfo keys. |
| `still FILE` | Saves one camera frame as a JPEG. The camera can only be opened by one process and the recorder holds it, so this takes a frame from the end of the newest complete segment in the recorder's buffer (`/dev/shm/derbynet-replay/segments`); if there are none, it copies the setup page's `preview.jpg`. It fails if the recorder isn't running. |
| `test` | Sends DerbyNet's test replay (the `TEST` command the camera setup page's "Test replay" button sends) by calling DerbyNet's PHP directly through `raceinfo.php test`, as the recorder's user, so no login is needed. It fails if DerbyNet dropped the command because no replay is connected (the recorder isn't running or reporting), or only queued it for polling replay pages because it couldn't send it over the WebSocket (`derbynet-replay-ws` down, or `_ws_trigger_port` unset). The recorder cuts the last `replay-skipback` plus `replay-record-after`. |

`sudo derbynet-replay --status` prints the last report as JSON (the file is
owner-only, since an RTSP camera's url can hold a password); the same report is
on the camera setup page (`replay-setup.php`).

## Build and publish

`ant -Dsoffice=/usr/bin/soffice -Drelease-series=venue dist.debian`, run at the
repository root, builds `derbynet-replay_*.deb` next to the other packages (in
the directory above the checkout). `-Drelease-series` must not contain a `/`. The `venue-server-deb` workflow publishes it as
`derbynet-replay-venue.deb` and `.sha256` in the same release as the server
package, and `derby-update` installs it from there.

## Tests

```
python3 -m pytest extras/replay-recorder/tests -q
cd extras/websocket && NODE_PATH=/usr/share/nodejs node --test test/
bats extras/venue/tests      # includes the maintainer scripts and the ctl script
```
