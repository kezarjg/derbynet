# Building and updating DerbyNet on the venue PC — design

Date: 2026-11-29
Status: draft, awaiting approval
Related: `2026-11-28-next-race-handoff.md` (the venue PC itself),
`2026-11-27-venue-cloud-mirror-design.md`, `2026-11-27-replay-recorder-design.md`.

## Why

DerbyNet now runs on the venue PC, a Dell Inspiron 3050 running Debian 13,
hostname `derby-venue`. It's at `172.20.102.10` behind the derby router and at
`100.64.0.7` on kezarnet. The user does all pre-race setup on that machine
over kezarnet, so it's the only DerbyNet instance anyone edits. Planned work
(the permission fix, the mirror endpoint, the replay recorder) changes server
code, so the server has to come from the user's fork
(`github.com/kezarjg/derbynet`), not upstream's apt package. The user wants to
be able to install and update it **without depending on devbox**.

## Goals

- A server package (`derbynet-server` `.deb`) is built from the fork
  automatically and published where the venue PC can fetch it.
- One command on the venue PC installs the newest build. It backs up the
  race data first and can undo the update.
- The timer stays on the official `derbynet-timer` apt package (decided
  2026-11-29).
- A fresh machine can be brought up with one bootstrap command.

## Non-goals

- Building the timer or extras from the fork.
- A self-hosted apt repository.
- Automatic, unattended updates. Updates happen only when someone runs the
  command.
- The mirror's container image. That's part of the mirror work, though it can
  reuse this workflow later.

## Anti-goals

- An update loses or damages race data.
- Upstream's apt repo silently replaces the fork's server package.
- Secrets (role passwords, event data) end up in a public build.
- An update fails halfway and leaves DerbyNet down with no way back.

## Constraints and findings

- The fork already has DerbyNet's own packaging. `ant dist.debian` (root
  `build.xml`, which calls `installer/debian/build.xml`) builds
  `derbynet-server`, `derbynet-timer` and `derbynet-extras`. The server
  version is `11.0-@BUILD@`, with `@BUILD@` set to the git commit count.
- The commit counts nearly collide: the fork's `master` is at 1865 and
  upstream's at 1862. Upstream's apt repo currently ships `11.0-1826`. Without
  a suffix, an upstream release could carry the same or a higher number than
  a fork build.
- The server package installs the website under `/var/www/html/derbynet`. Race
  data and settings live in `/var/lib/derbynet` and
  `/var/www/html/derbynet/local`, which the package creates but never ships.
  That's why public builds carry no secrets and upgrades keep the data.
- The fork is public, so GitHub Actions minutes are free and unlimited.
  Release assets can be up to 2 GB each with no total cap. Workflow artifacts
  expire after 90 days, so builds go to releases. Actions is enabled on the
  fork, and its existing workflows (electron, jpackage) only run when started
  by hand.
- The PDF docs step needs LibreOffice and is skipped when it isn't installed.
- The venue PC reaches GitHub through the derby router. The school's web
  filter may block it, so updates happen at home before race day.

## Approaches considered

- **A. Build on devbox, push to the venue PC over kezarnet.** Simplest, but
  every update goes through devbox.
- **B. GitHub Actions builds the package, and the venue PC pulls it
  (chosen 2026-11-29).** The user can update the box without devbox.
- **C. Build on the venue PC from a git checkout.** Self-contained, but puts
  a JDK and build tools on the 2 GB race machine, and builds there are slow.
  Rejected.

## Design

### Build (GitHub Actions, in the fork)

- Workflow `.github/workflows/venue-server-deb.yml`.
- **Triggers:**
  - a push to the deploy branch **`venue`**: whatever is merged into `venue`
    is what the venue PC can install
  - manual dispatch with a ref input, for test builds of any branch
- **Steps:** check out with full history (the commit count needs it), set up
  a JDK and Ant, run the existing `ant dist.debian`, and keep only the
  `derbynet-server` `.deb`.
- **Version:** `11.0-<commit count>+kezar.<short sha>`, for example
  `11.0-1866+kezar.ab12cd3`. Debian sorts the `+kezar` suffix above the plain
  upstream number, and the sha shows exactly which commit is installed.
- **Publishing:** each build becomes a GitHub release tagged
  `venue-<count>-<short sha>`. Its assets are:
  - the `.deb`
  - a `.sha256` file
  - a stable-named copy, `derbynet-server-venue.deb`, so
    `releases/latest/download/derbynet-server-venue.deb` always means the
    newest build
  - `derby-update` and `derby-bootstrap` (below), so the box can update its
    own tools

  Builds from `venue` are marked "latest". Manual test builds are
  pre-releases and never become "latest". Old releases are pruned to the
  last 10.

### `derby-update` (on the venue PC)

A shell script installed at `/usr/local/sbin/derby-update`. Its source lives
in the fork at `extras/venue/`.

- **`derby-update`** (no arguments):
  1. Fetch the latest release's `.deb` and `.sha256`, and verify the
     checksum.
  2. Compare with the installed version. If it's the same, say so and stop.
  3. **Back up race data:** a timestamped tarball of `/var/lib/derbynet` and
     `/var/www/html/derbynet/local` in `/var/backups/derbynet/`, keeping the
     last 20. SQLite databases are copied with `sqlite3 .backup` (or with the
     server briefly stopped) so the copy is consistent.
  4. Keep the currently installed `.deb` in `/var/cache/derby-update/`, the
     last 5.
  5. `apt-get install` the new `.deb` (apt pulls in nginx and PHP if they're
     missing).
  6. **Health check:** `http://localhost/derbynet/` answers, and a basic query
     returns valid JSON. If the check fails, offer the rollback.
- **`derby-update --version <tag>`:** install a specific release, including a
  test build.
- **`derby-update --rollback`:** reinstall the previous cached `.deb`. It
  doesn't touch the data. Restoring a data backup is a separate, explicit
  `--restore <backup>`, because rolling back code is common and rolling back
  data rarely is.
- **`derby-update --status`:** show the installed version, the latest
  available version and the most recent backups.
- It refuses to run while a heat is running: it checks that DerbyNet doesn't
  have a heat in progress, unless `--force` is given.

### `derby-bootstrap` (first install on a fresh machine)

Run once, by downloading it from the latest release:

1. Add upstream's apt repo (`https://derbynet.org/debian stable main`) and its
   key, **for the timer only**. An apt pin gives `derbynet-server` from
   derbynet.org priority -1, so it can never replace the fork's build.
2. `apt-get install derbynet-timer` and `sqlite3`.
3. Install `derby-update` and run it to install the fork's server.
4. Write `/etc/derbynet.conf` for the timer with
   `DERBYNET_SERVER="http://localhost/derbynet"`, the Timer role and `-x`
   (headless). The Timer password is set after DerbyNet's own setup
   (`setup.php`), never in the package.

### Developer loop (unchanged by this design)

During development, devbox can still copy changed website files straight to
the venue PC over kezarnet for quick tests. Anything meant to stay goes
through `venue` and `derby-update`, so the box always ends up on a published
build.

## Calls made by Claude (not discussed with the user)

- The deploy branch is named `venue`. Merging into it is the "release"
  action.
- Version format `11.0-<count>+kezar.<sha>`, plus an apt pin, so upstream's
  repo can never override the fork's server.
- Code rollback and data restore are separate commands.
- `derby-update` refuses to run mid-heat unless forced.
- Only the server package is published, even though `ant dist.debian` builds
  all three.
- The scripts live in the fork (`extras/venue/`), so the builds publish them
  and the box can update its own tools.

## Left to the builder

- The exact Actions used (JDK setup, release upload, release pruning).
- How the version suffix is passed into Ant (for example
  `-Dgit-rev-count=...`, or editing the control template in the workflow).
- How `derby-update` detects a heat in progress (for example a
  `query.poll` or `query.current-heat` request to localhost).
- The `.sha256` format and the download tool (`curl`).

## How we'll know it works

- A push to `venue` produces a release with the `.deb` within a few minutes.
- `derby-bootstrap` on the venue PC leaves the server and timer installed,
  with DerbyNet answering at `http://172.20.102.10/derbynet/` and
  `http://100.64.0.7/derbynet/`.
- A second push followed by `derby-update` upgrades it, and the backup and
  cached `.deb` exist. `--rollback` returns to the previous version with the
  data intact.
- `apt-get upgrade` on the venue PC never replaces the fork's server with
  upstream's.
