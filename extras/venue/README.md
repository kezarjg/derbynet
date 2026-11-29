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
| `sudo derby-update --restore /var/backups/derbynet/derbynet-….tar.gz` | Puts a data backup back. It takes a safety backup first and restarts php-fpm. |
| `derby-update --status` | Shows the installed version, the latest version and the newest backups. |
| add `--force` | Runs even while a heat is staged or running. Normally it refuses. |

- **Backups:** `/var/backups/derbynet/` keeps 20. Each one covers
  `/var/lib/derbynet` and `/var/www/html/derbynet/local`, and SQLite files
  are copied with `sqlite3 .backup`.
- **Package cache:** `/var/cache/derby-update/` keeps 5.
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

The service stays inactive until `/etc/derby-mirror.conf` exists. Create it as
root with mode 0600:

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
characters (`!`, `&`, `=`, `$` and others).

| Command | What it does |
| --- | --- |
| `sudo systemctl start derby-mirror` | Starts the agent (after the config exists). |
| `sudo systemctl stop derby-mirror` | Stops it. |
| `systemctl status derby-mirror` | Shows whether it is running. |
| `sudo derby-mirror --status` | Shows the agent's sync state. |
| `sudo derby-mirror --once` | Runs a single sync and exits. |
| `sudo derby-mirror --clear-votes` | Clears the votes on the mirror first, then on the venue. It takes the agent lock, so it waits up to a minute for a running sync to finish. |

## Tests

```
bats extras/venue/tests && shellcheck extras/venue/derby-update extras/venue/derby-bootstrap && php -l extras/venue/derby-mirror
```

Every path and URL can be overridden with `DERBY_*` environment variables
(see the top of each script), so the tests never touch the system.
