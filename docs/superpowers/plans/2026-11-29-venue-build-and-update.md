# Venue Build and Update Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** GitHub Actions builds the fork's `derbynet-server` `.deb` and
publishes it as a release, and `derby-update` and `derby-bootstrap` install
and update it on the venue PC.

**Architecture:** There are two bash scripts in `extras/venue/`. Each is
sourceable for tests, so it only runs `main` when executed directly. One
workflow tests the scripts, runs the existing `ant dist.debian` with a
`+kezar` version, and publishes a GitHub release. Its assets are the
stable-named `.deb`, its checksum and both scripts. The venue PC pulls
releases over HTTPS.

**Tech Stack:** bash, bats (tests), shellcheck, GitHub Actions (`gh` CLI on
the runner), Ant and JDK 17, LibreOffice (docs PDFs), dpkg/apt, jq, sqlite3,
curl.

**Spec:** `docs/superpowers/specs/2026-11-29-venue-build-and-update-design.md`

## Global Constraints

- Work on branch `feature/venue-deploy`, created from `master`. The deploy
  branch is **`venue`**.
- Release base URL: `https://github.com/kezarjg/derbynet/releases`
- Server package version: `11.0-<git rev-list --count HEAD>+kezar.<git rev-parse --short=7 HEAD>`,
  produced by passing `-Dgit-rev-count="<count>+kezar.<sha>"` to Ant.
  Verified on devbox 2026-11-29: `ant -Dsoffice=/usr/bin/soffice -Dgit-rev-count=1865+kezar.774bf40 dist.debian`
  gives `derbynet-server` `11.0-1865+kezar.774bf40` in about 30 s. The
  `.deb`s land in the **parent of the repo directory** as
  `derbynet-server_<series>-<rev>-<date>.deb`.
- The docs step needs LibreOffice: install `libreoffice-writer-nogui` and pass
  `-Dsoffice=/usr/bin/soffice`. Without it, the `quickref` target fails.
- Release tag `venue-<count>-<sha>`. Assets:
  - `derbynet-server-venue.deb`
  - `derbynet-server-venue.deb.sha256` (`sha256sum` format, file name
    `derbynet-server-venue.deb`)
  - `derbynet-server_11.0-<count>+kezar.<sha>_all.deb` (versioned copy)
  - `derby-update`
  - `derby-bootstrap`

  Pushes to `venue` are published with `--latest`. Manual dispatches are
  published with `--prerelease`. Keep the newest 10 `venue-*` releases.
- On the box:
  - cache `/var/cache/derby-update` (keep 5 `.deb`s)
  - backups `/var/backups/derbynet` (keep 20 tarballs)
  - data `/var/lib/derbynet` and `/var/www/html/derbynet/local`
  - local URL `http://localhost/derbynet`
- Every path and URL above can be overridden with environment variables
  (names in Task 1), so tests never touch real system paths.
- Upstream apt repo: key `https://derbynet.org/debian/derbynet.gpg` goes to
  `/usr/share/keyrings/derbynet-archive-keyring.gpg`. The source line is
  `deb [arch=all signed-by=/usr/share/keyrings/derbynet-archive-keyring.gpg] https://derbynet.org/debian stable main`.
- No secrets in the repo, the scripts or the releases. The Timer password is
  set on the box after `setup.php`.

## Review Focus

1. **Download fails or is truncated** (GitHub blocked, or a dropped
   connection): `derby-update` stops before touching anything and leaves the
   installed version, data and cache unchanged. Test in Task 1.
2. **Fresh server not set up yet** (no database, so `action.php` returns an
   error or the setup page): the heat guard treats it as "not racing", the
   backup succeeds with no SQLite files, and the health check accepts any
   valid JSON object. Tests in Tasks 2 and 3.
3. **A SQLite file in use during backup:** each database is copied with
   `sqlite3 <db> ".backup <dest>"`, never with `cp`. Test in Task 2 (asserts
   that the backup copy opens and has the same tables).
4. **An upstream `derbynet-server` appears in apt:** the pin keeps the fork's
   build installed. Test in Task 4 (pin file content), with a live check in
   Task 6 (`apt-cache policy`).
5. **Rollback with nothing older in the cache:** `--rollback` reports "no
   earlier version cached" and exits non-zero without changing anything. Test
   in Task 3.

---

### Task 1: `derby-update` — fetch, verify, status

**Files:**
- Create: `extras/venue/derby-update` (executable bash, `set -euo pipefail`)
- Create: `extras/venue/tests/helpers.bash` (stubs)
- Create: `extras/venue/tests/derby-update-fetch.bats`

**Interfaces:**
- Produces (environment overrides, with defaults from Global Constraints):
  `DERBY_RELEASE_BASE`, `DERBY_CACHE_DIR`, `DERBY_BACKUP_DIR`,
  `DERBY_DATA_DIRS` (space-separated), `DERBY_LOCAL_URL`,
  `DERBY_SBIN` (default `/usr/local/sbin`).
- Produces functions:
  - `asset_url TAG FILE`: echoes `$DERBY_RELEASE_BASE/latest/download/FILE`
    when TAG is `latest`, otherwise `$DERBY_RELEASE_BASE/download/TAG/FILE`
  - `fetch_release TAG DESTDIR`: downloads the `.deb` and `.sha256` with
    `curl -fsSL`, verifies them with `sha256sum -c`, echoes the `.deb` path,
    and returns 1 on any failure (it removes partial files)
  - `deb_version FILE`: runs `dpkg-deb -f FILE Version`
  - `installed_version`: runs `dpkg-query -W -f='${Version}' derbynet-server`,
    or prints an empty string if it isn't installed
  - `cmd_status`: prints `installed: <v|none>`, `latest: <v>` and the 3
    newest backups
- The script only calls `main "$@"` when executed directly
  (`[[ "${BASH_SOURCE[0]}" == "$0" ]]`), so tests can `source` it.
- `helpers.bash` provides a `stub CMD BODY` that writes a fake executable into
  `$BATS_TEST_TMPDIR/bin`, which is first on `PATH`. The tests stub `curl` to
  copy from a fixture directory, `dpkg-deb` and `dpkg-query`.

- [ ] **Step 1: Write the failing tests** in `derby-update-fetch.bats`:
  - `asset_url latest derbynet-server-venue.deb` → `https://github.com/kezarjg/derbynet/releases/latest/download/derbynet-server-venue.deb`
  - `asset_url venue-1866-ab12cd3 derby-update` → `…/releases/download/venue-1866-ab12cd3/derby-update`
  - `fetch_release latest $dir` with a matching checksum: prints
    `$dir/derbynet-server-venue.deb`, and the status is 0
  - `fetch_release` with a mismatched checksum: status 1, and `$dir` contains
    no `.deb`
  - `fetch_release` when the curl stub exits 22: status 1, and nothing is
    left in `$dir` (Review Focus 1)
  - `cmd_status` with the `dpkg-query` stub failing: output contains
    `installed: none`
- [ ] **Step 2: Run them and confirm they fail.**
  Run: `bats extras/venue/tests/derby-update-fetch.bats`
  Expected: failures (the script doesn't exist yet).
- [ ] **Step 3: Implement** the variables and functions above, plus `main`,
  which dispatches `--status` and prints usage for unknown flags (exit 2).
- [ ] **Step 4: Run the tests and shellcheck.**
  Run: `bats extras/venue/tests/derby-update-fetch.bats && shellcheck extras/venue/derby-update`
  Expected: all pass, and shellcheck reports nothing.
- [ ] **Step 5: Commit.**
  `git add extras/venue && git commit -m "venue: derby-update fetch/verify/status"`

### Task 2: `derby-update` — racing guard, backup and restore

**Files:**
- Modify: `extras/venue/derby-update`
- Create: `extras/venue/tests/derby-update-data.bats`

**Interfaces:**
- Consumes: the Task 1 variables and `stub`.
- Produces:
  - `racing_now`: GETs `$DERBY_LOCAL_URL/action.php?query=poll&values=timer-state`.
    Returns 0 only if `jq -r '."timer-state".state'` is `3` (staging) or `4`
    (running). Any curl or jq failure returns 1, meaning not racing (Review
    Focus 2).
  - `backup_data`: creates `$DERBY_BACKUP_DIR/derbynet-<YYYYmmdd-HHMMSS>.tar.gz`
    from `$DERBY_DATA_DIRS` and echoes its path. Every `*.sqlite*` and
    `*.db` file under them is captured with `sqlite3 SRC ".backup DEST"` into
    a staging copy, never copied raw. Afterwards it calls
    `prune "$DERBY_BACKUP_DIR" 'derbynet-*.tar.gz' 20`.
  - `prune DIR GLOB KEEP`: deletes all but the KEEP newest matches by mtime.
  - `cmd_restore FILE`: refuses if `racing_now` and there's no `--force`
    (exit 3). Otherwise it calls `backup_data` first, extracts FILE back over
    `$DERBY_DATA_DIRS` and runs `systemctl restart php*-fpm`.

- [ ] **Step 1: Write the failing tests:**
  - `racing_now` with the curl stub returning `{"timer-state":{"state":4}}` →
    status 0. With `{"timer-state":{"state":2}}` → 1. With an HTML body → 1.
    With curl exiting 7 → 1.
  - `backup_data` on a data directory that holds a real SQLite database
    created with `sqlite3 t.sqlite3 "create table racers(id int); insert into racers values (1);"`:
    the tarball exists, and the extracted copy returns `1` for
    `select count(*) from racers` (Review Focus 3).
  - `backup_data` on data directories with no databases: status 0, and the
    tarball exists (Review Focus 2).
  - `prune` with 22 files and KEEP 20 leaves the 20 newest.
  - `cmd_restore` while the racing stub returns 0 and without `--force` →
    status 3, and the data is unchanged.
- [ ] **Step 2: Run them and confirm they fail.**
  Run: `bats extras/venue/tests/derby-update-data.bats`. Expected: failures.
- [ ] **Step 3: Implement** the functions above, and add `--restore FILE [--force]` to `main`.
- [ ] **Step 4: Run all tests and shellcheck.**
  Run: `bats extras/venue/tests && shellcheck extras/venue/derby-update`. Expected: pass.
- [ ] **Step 5: Commit.**
  `git commit -am "venue: derby-update racing guard, backup, restore"`

### Task 3: `derby-update` — install, health check, rollback, self-update

**Files:**
- Modify: `extras/venue/derby-update`
- Create: `extras/venue/tests/derby-update-install.bats`

**Interfaces:**
- Consumes: Tasks 1 and 2.
- Produces:
  - `health_check`: `curl -fsS $DERBY_LOCAL_URL/` succeeds, and the poll URL
    body passes `jq -e 'type=="object"'`. Returns 0 or 1.
  - `cmd_update [TAG]` (TAG defaults to `latest`), in this order:
    1. refuse if `racing_now` and there's no `--force` (exit 3)
    2. `fetch_release` to a temp directory
    3. if the version equals `installed_version`, print `already at <v>` and
       exit 0
    4. `backup_data`
    5. copy the new `.deb` to `$DERBY_CACHE_DIR/derbynet-server_<version>_all.deb`
       and `prune` to 5
    6. `apt-get install -y --allow-downgrades <cached deb>`
    7. `health_check`. On failure, print `health check failed; run derby-update --rollback`
       and exit 4
    8. download `derby-update` from the same TAG and install it to
       `$DERBY_SBIN` with mode 0755 if it differs
  - `cmd_rollback`: picks the highest-versioned cached `.deb` that is lower
    than `installed_version` (compared with `dpkg --compare-versions`). It
    installs it with `--allow-downgrades` and doesn't touch the data. If
    there's none, it prints `no earlier version cached` and exits 5 (Review
    Focus 5).
  - `main` dispatches: no arguments → `cmd_update latest`,
    `--version TAG` → `cmd_update TAG`, `--rollback`, `--status`,
    `--restore`, and `--force` as a modifier.

- [ ] **Step 1: Write the failing tests**, with stubs for `apt-get` (it
  records its arguments to a file) and `dpkg-query`:
  - The installed version equals the fetched version → output
    `already at 11.0-1866+kezar.ab12cd3`, and `apt-get` isn't called.
  - A newer fetched version → `apt-get` is called with
    `install -y --allow-downgrades $DERBY_CACHE_DIR/derbynet-server_11.0-1867+kezar.cd34ef5_all.deb`,
    and a backup tarball exists.
  - `fetch_release` fails → exit is non-zero, there's no backup, and
    `apt-get` isn't called (Review Focus 1).
  - The health stub fails after install → exit 4, and the output mentions
    `--rollback`.
  - `cmd_rollback` with cached `1865` and `1866` while `1867` is installed →
    it installs the `1866` file. With only `1867` cached → exit 5 with
    `no earlier version cached`.
  - `racing_now` returns 0 → `cmd_update` exits 3 unless `--force` is given.
- [ ] **Step 2: Run them and confirm they fail.**
  Run: `bats extras/venue/tests/derby-update-install.bats`. Expected: failures.
- [ ] **Step 3: Implement** the functions and dispatch above.
- [ ] **Step 4: Run all tests and shellcheck.**
  Run: `bats extras/venue/tests && shellcheck extras/venue/derby-update`. Expected: pass.
- [ ] **Step 5: Commit.**
  `git commit -am "venue: derby-update install, health check, rollback"`

### Task 4: `derby-bootstrap`

**Files:**
- Create: `extras/venue/derby-bootstrap` (executable bash, sourceable like `derby-update`)
- Create: `extras/venue/tests/derby-bootstrap.bats`

**Interfaces:**
- Consumes: the `DERBY_RELEASE_BASE` and `DERBY_SBIN` conventions.
- Produces (environment overrides): `DERBY_ETC` (default `/etc`) and
  `DERBY_KEYRINGS` (default `/usr/share/keyrings`).
- Functions:
  - `write_apt_source`: writes `$DERBY_ETC/apt/sources.list.d/derbynet.list`
    with the exact source line from Global Constraints. It fetches the key
    with `curl -fsSL https://derbynet.org/debian/derbynet.gpg` to
    `$DERBY_KEYRINGS/derbynet-archive-keyring.gpg`.
  - `write_apt_pin`: writes `$DERBY_ETC/apt/preferences.d/derbynet-server-fork`
    with exactly:
    ```
    Package: derbynet-server
    Pin: origin derbynet.org
    Pin-Priority: -1
    ```
  - `write_timer_conf`: writes `$DERBY_ETC/derbynet.conf` only if it's absent,
    with `DERBYNET_SERVER="http://localhost/derbynet"` and `TIMER_ARGS` lines
    for `-u Timer` and `-x`. There's no `-p` line, and a comment says to add
    the Timer password after `setup.php`.
  - `main`: runs `apt-get install -y curl ca-certificates jq sqlite3`, then
    `write_apt_source`, `write_apt_pin`, `apt-get update`,
    `apt-get install -y derbynet-timer`, then downloads `derby-update` from
    `latest` into `$DERBY_SBIN`, runs `derby-update`, and finally runs
    `write_timer_conf`.

- [ ] **Step 1: Write the failing tests:**
  - `write_apt_pin` creates the file with exactly those three lines (Review
    Focus 4).
  - `write_apt_source` writes the exact source line, and the key path exists
    (curl stub).
  - `write_timer_conf` on an empty `$DERBY_ETC` creates a file containing
    `DERBYNET_SERVER="http://localhost/derbynet"` and `-x`, and not `-p`.
  - A second `write_timer_conf` call doesn't change an existing file (compare
    checksums before and after).
- [ ] **Step 2: Run them and confirm they fail.**
  Run: `bats extras/venue/tests/derby-bootstrap.bats`. Expected: failures.
- [ ] **Step 3: Implement** the functions above.
- [ ] **Step 4: Run all tests and shellcheck.**
  Run: `bats extras/venue/tests && shellcheck extras/venue/derby-*`. Expected: pass.
- [ ] **Step 5: Commit.**
  `git add extras/venue && git commit -m "venue: derby-bootstrap"`

### Task 5: Release workflow

**Files:**
- Create: `.github/workflows/venue-server-deb.yml`

**Interfaces:**
- Consumes: the scripts and tests from Tasks 1–4.
- Produces: releases tagged `venue-<count>-<sha>`, with the assets listed in
  Global Constraints.

- [ ] **Step 1: Write the workflow:**
  - **Triggers:** `push` on branches `[venue]`, and `workflow_dispatch` with
    input `ref` (default `venue`).
  - **Permissions:** `contents: write`.
  - **Job `test`** (`ubuntu-latest`): checkout, `sudo apt-get install -y bats shellcheck jq sqlite3`,
    `bats extras/venue/tests`, `shellcheck extras/venue/derby-*`.
  - **Job `build`** (`needs: test`):
    1. `actions/checkout` with `fetch-depth: 0` and `ref: ${{ inputs.ref || github.ref }}`
    2. `actions/setup-java` with Temurin 17
    3. `sudo apt-get install -y ant libreoffice-writer-nogui`
    4. compute `COUNT` and `SHA`
    5. `ant -Dsoffice=/usr/bin/soffice -Dgit-rev-count="$COUNT+kezar.$SHA" dist.debian`
    6. copy `../derbynet-server_*.deb` to `out/derbynet-server-venue.deb`, and
       also to `out/derbynet-server_11.0-$COUNT+kezar.${SHA}_all.deb`
    7. `cd out && sha256sum derbynet-server-venue.deb > derbynet-server-venue.deb.sha256`
    8. copy both scripts into `out/`
    9. `gh release create "venue-$COUNT-$SHA" out/* --target <sha> --title "venue build $COUNT ($SHA)"`,
       adding `--latest` when the event is `push`, or `--prerelease` when it's
       `workflow_dispatch`
    10. prune: `gh release list --limit 100 --json tagName,createdAt`, filter
        to `venue-*`, sort newest first, and run
        `gh release delete <tag> --yes --cleanup-tag` on everything after the
        tenth
- [ ] **Step 2: Lint the workflow.**
  Run: `actionlint .github/workflows/venue-server-deb.yml` (download the
  actionlint binary into the scratchpad if it's missing).
  Expected: no output.
- [ ] **Step 3: Commit.**
  `git add .github/workflows/venue-server-deb.yml && git commit -m "venue: GitHub Actions build and release of derbynet-server"`
- [ ] **Step 4: Live run.** Ask the user before pushing. Push
  `feature/venue-deploy` and create **`venue`** from it:
  `git push origin feature/venue-deploy && git push origin feature/venue-deploy:venue`.
  Then: `gh run watch -R kezarjg/derbynet $(gh run list -R kezarjg/derbynet -w venue-server-deb.yml -L1 --json databaseId -q '.[0].databaseId')`
  Expected: both jobs succeed. `gh release view -R kezarjg/derbynet --json tagName,isLatest,assets`
  shows a `venue-…` tag, `isLatest: true` and all 5 assets.

### Task 6: Bring up the venue PC and prove update and rollback

**Files:**
- Create: `extras/venue/README.md` (bootstrap, update, rollback, restore and
  status commands, and the environment variables)
- Modify: `docs/superpowers/specs/2026-11-28-next-race-handoff.md` (record the
  installed version and the procedure)

**Interfaces:**
- Consumes: the release from Task 5. The venue PC is reached with
  `ssh -i ~/infrastructure/shared/ssh-keys/derby-venue-pc derby@100.64.0.7`.

- [ ] **Step 1: Bootstrap.** On the venue PC:
  `curl -fsSL https://github.com/kezarjg/derbynet/releases/latest/download/derby-bootstrap | sudo bash`.
  Expected: it ends with `derby-update` reporting the installed version.
- [ ] **Step 2: Verify the install.**
  - `dpkg-query -W derbynet-server derbynet-timer` shows `11.0-…+kezar.…` and
    upstream's timer.
  - `apt-cache policy derbynet-server` shows derbynet.org at priority `-1`
    (Review Focus 4).
  - `curl -s -o /dev/null -w '%{http_code}' http://172.20.102.10/derbynet/`
    → `200`, and the same through `100.64.0.7`.
  - `systemctl is-enabled derbynet-timer` → `enabled`.
- [ ] **Step 3: A no-op update.** `sudo derby-update` → `already at <v>`.
- [ ] **Step 4: A real update.** Make an empty commit on `venue`
  (`git commit --allow-empty -m "venue: test release"`, then push after asking
  the user). Wait for the release, then run `sudo derby-update`.
  Expected: the new version is installed, a tarball exists in
  `/var/backups/derbynet/`, and 2 `.deb`s are in `/var/cache/derby-update/`.
- [ ] **Step 5: Roll back.** `sudo derby-update --rollback` → the previous
  version is installed, `/var/lib/derbynet` is unchanged, and the health check
  passes. Then run `sudo derby-update` again to return to the latest.
- [ ] **Step 6: Write the README and handoff update, then commit.**
  `git add extras/venue/README.md docs/superpowers/specs/2026-11-28-next-race-handoff.md && git commit -m "venue: README and handoff update"`
- [ ] **Step 7: Merge to `master`.** Ask the user, then open a PR from
  `feature/venue-deploy` to `master` on the fork, so `workflow_dispatch` is
  available from the default branch.
