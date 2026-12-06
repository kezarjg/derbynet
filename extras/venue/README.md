# Venue PC: installing and updating DerbyNet

The venue PC runs the fork's DerbyNet server, built by GitHub Actions
(`.github/workflows/venue-server-deb.yml`), and upstream's timer from
derbynet.org. Design:
`docs/superpowers/specs/2026-11-29-venue-build-and-update-design.md`
(branch `feature/venue-mirror`).

## Releasing a build

- **To make a build the one `derby-update` installs**, merge it into the
  **`venue`** branch and push. The workflow tests the scripts, builds
  `derbynet-server` as `11.0-<commit count>+kezar.<sha>`, and publishes
  release `venue-<count>-<sha>` marked *latest*.
- **For a test build of any branch**, go to Actions → venue-server-deb → Run
  workflow → `ref`. That gives a pre-release, which you install with
  `derby-update --version <tag>`.
- The newest 10 full releases and the newest 10 test builds are kept, and the current *latest* is never deleted.

## First install (fresh Debian 13)

```
curl -fsSL https://github.com/kezarjg/derbynet/releases/latest/download/derby-bootstrap | sudo bash
```

This does the following:

- adds derbynet.org's apt repo (for the timer) and pins its
  `derbynet-server` to priority -1, so it never replaces the fork's build
- installs `derbynet-timer`, `jq`, `sqlite3` and `curl`
- installs `/usr/local/sbin/derby-update` and runs it to install the server
- points `/etc/derbynet.conf` at `http://localhost/derbynet` (Timer role,
  headless `-x`)
- creates `derbynet-timer.service`, which runs as the `derbytimer` user in
  `dialout` and restarts on failure

It's safe to run again.

**Then:** open `http://<venue PC>/derbynet/`, run DerbyNet's setup, and if
the Timer role has a password, add
`TIMER_ARGS="$TIMER_ARGS -p <password>"` to `/etc/derbynet.conf` and run
`sudo systemctl restart derbynet-timer`. Until setup is done, the timer
can't log in and systemd retries it every 5 s. That's expected, and its logs
in `/var/lib/derbynet-timer` grow by about 1 KB a minute.

## Day to day

| Command | What it does |
|---|---|
| `sudo derby-update` | Installs the latest build. It backs up the data first, keeps the package for rollback, checks that the site answers, and refreshes its own copy. |
| `sudo derby-update --version venue-1873-84857d2` | Installs a specific release, including test builds. |
| `sudo derby-update --rollback` | Reinstalls the newest cached build older than the installed one. Code only; the data isn't touched. |
| `sudo derby-update --restore /var/backups/derbynet/derbynet-….tar.gz` | Puts a data backup back. It takes a safety backup first, stops php-fpm and the mirror agent (if it's running) while it extracts, removes stale SQLite journal/WAL files beside the restored databases, then starts them again. |
| `derby-update --status` | Shows the installed version, the latest version and the newest backups. |
| add `--with-replay` | Also installs the replay recorder (`derbynet-replay`, see `extras/replay-recorder/README.md`). Once it is installed, every `derby-update` upgrades it, after the server (it depends on it), from `derbynet-replay-venue.deb` in the same release. It isn't backed up or rolled back by `--rollback`, and a problem with it is reported (exit status 8) without undoing the server update. |
| add `--force` | Runs even while a heat is staged or running. Normally it refuses. |

- **Backups:** `/var/backups/derbynet/` keeps 20. Each one covers
  `/var/lib/derbynet` and `/var/www/html/derbynet/local`, and SQLite files
  are copied with `sqlite3 .backup`, waiting up to 15 s for DerbyNet's
  writes, with one retry. The copy is staged in `/var/backups/derbynet/.stage.*`
  (not the small tmpfs `/tmp`) and removed afterwards; the backup is refused if
  that disk lacks room for twice the data.
- **Package cache:** `/var/cache/derby-update/` keeps 5 server packages and 5 replay packages.
- **Setup files:** DerbyNet's own package deletes `local/config-database.inc`
  and `local/config-roles.inc` on every upgrade (its `prerm` doesn't tell an
  upgrade from a removal). `derby-update` saves them before installing and
  puts them back, so a plain `apt-get install` of a server `.deb` loses your
  setup, but `derby-update` doesn't.
- **Health check:** passes when `action.php?query=poll` returns a JSON object,
  or, on a fresh install that hasn't been set up, when it redirects to
  `setup.php`.
- **Updates need GitHub,** so update at home. A school's web filter may block
  `github.com`.

## Mirror agent

`derby-mirror` is a PHP CLI agent (installed to `/usr/local/sbin`, run by the
`derby-mirror` systemd service) that copies the race to the public read-only
mirror and brings votes cast on the mirror back into the venue database. The
venue stays the authority. It needs php-cli with pdo_sqlite, which the
`derbynet-server` package already pulls in. `derby-bootstrap` installs it and
`derby-update` refreshes it, restarting the service only if it was running.

The service runs as the system user `derbymirror` (created by
`derby-bootstrap`, its own group plus `www-data`), with primary group
`www-data`, so it can write the venue's SQLite database like the web server
does; `SupplementaryGroups=derbymirror` lets it read its 0640 `root:derbymirror`
config. To verify on the venue:
`sudo systemd-run -p User=derbymirror -p Group=www-data -p SupplementaryGroups=derbymirror --wait --pipe cat /etc/derby-mirror.conf >/dev/null && echo readable`.
Its state is in `/var/lib/derby-mirror` (owned by `derbymirror`). That
needs the event's database file **and its directory** to be group-writable
for `www-data`. DerbyNet's own setup creates event folders 0777 and databases
0666, so normally there's nothing to do. Check with
`ls -ld /var/lib/derbynet/2027/Pack166 /var/lib/derbynet/2027/Pack166/*.sqlite3`;
if either lacks group write, run `sudo chgrp www-data <path>` and
`sudo chmod g+w <path>` on it. An agent that can't write the database fails
every round with "attempt to write a readonly database" in
`journalctl -u derby-mirror`.

**Upgrading a box set up before this** (the agent used to run as root): run
`derby-bootstrap` again. It creates the user, rewrites the unit, makes an
existing config `0640 root:derbymirror` and restarts a running agent.

The service stays inactive until `/etc/derby-mirror.conf` exists. Create it
readable by root and the agent only:

```
sudo install -m 0640 -o root -g derbymirror /dev/null /etc/derby-mirror.conf
sudoedit /etc/derby-mirror.conf
```

```
mirror_url = "https://mirror.example.org/derbynet"
token = "the-shared-secret"
public_url = "https://derby.example.org"
; optional
; venue_config_dir = "/var/www/html/derbynet/local"
; state_dir = "/var/lib/derby-mirror"
; website_dir = "/var/www/html/derbynet"
```

Quote the `token` value: PHP's `parse_ini_file` mangles unquoted special
characters (`!`, `&`, `=`, `$` and others). `mirror_url` must be `https://`
(plain `http://` is refused, except to `127.0.0.1` or `localhost` for tests),
and the agent never follows a redirect, so the token goes nowhere else.

What the agent does on its own, every 2 s (backing off up to 30 s while
tables or votes fail):

- **Votes:** each voter's choices on the mirror replace theirs at the venue,
  for every award on the venue's ballot, including a withdrawn vote. A voter
  the mirror doesn't have, or a mirror voter without any vote, changes nothing.
- **Photos** get at most about 3 s per round; the rest follow in later rounds,
  and photo trouble never holds up tables or votes. A photo the mirror refuses
  5 times, or one over 15 MiB, is given up until the file changes (see
  `photos_given_up` and `photo_error` in `--status`).
- **The mirror lost its data** (it was re-created empty): the agent notices
  the mirror's new instance id and sends every table and photo again. Votes at
  the venue are kept; a voter the old mirror brought in keeps their venue votes;
  only an award they vote for again on the new mirror is replaced (they can't
  withdraw a vote there).
- **The venue switched events** (another database in `setup.php`): the agent
  logs `VENUE DATABASE CHANGED`, clears the mirror's votes (they belong to the
  old event, which already has every vote pulled up to then; a vote cast in the
  last couple of seconds before the switch is lost), and sends the new event in
  full.

| Command | What it does |
| --- | --- |
| `sudo systemctl enable --now derby-mirror` | Starts the agent now and at every boot (after the config exists). |
| `sudo systemctl disable --now derby-mirror` | Stops it and keeps it off across reboots. (`derby-bootstrap` enables it, so a plain `stop` lasts only until the next boot.) |
| `systemctl status derby-mirror` | Shows whether it is running. |
| `sudo derby-mirror --status` | Shows the agent's state: `state` (`running` while a round is under way, then `ok` or `failing`), `started`, `last_attempt`, the last round's result (`ok`, `error`, `tables_sent`) and the photo step (`photos_sent`, `photos_pending`, `photos_given_up`, `photo_error`). It reports "never run" only if the agent has never started. |
| `sudo -u derbymirror derby-mirror --once` | Runs a single sync and exits. |
| `sudo -u derbymirror derby-mirror --force-all` | With `--once` (or the loop): forgets what the mirror has, tables and photos, and sends everything again. Rarely needed: an empty mirror is noticed by itself. |
| `sudo -u derbymirror derby-mirror --clear-votes` | Clears the votes on the mirror first, then on the venue. It takes the agent lock, so it waits up to 60 s for a running sync to finish. Plain `sudo` (as root) also works. |

## Tests

```
bats extras/venue/tests && shellcheck extras/venue/derby-update extras/venue/derby-bootstrap && php -l extras/venue/derby-mirror
```

Every path and URL can be overridden with `DERBY_*` environment variables
(see the top of each script), so the tests never touch the system.
