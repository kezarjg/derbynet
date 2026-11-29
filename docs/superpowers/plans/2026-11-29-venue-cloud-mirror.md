# Venue Cloud Mirror Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Parents follow the race and vote on a read-only DerbyNet copy at
`derbynet.scoutbarn.org` (K3s, Slate Hill), kept in step with the venue PC
every ~2 s. Votes flow back, and standings and winners stay hidden until the
coordinator releases them.

**Architecture:**
- **Fork code:**
  - a "mirror mode" in DerbyNet's PHP (`inc/mirror.inc`, enforced in
    `inc/authorize.inc` and `action.php`)
  - token-protected endpoints (`action.mirror.put`, `action.mirror.photo`,
    `action.mirror.clear-votes`, `query.mirror.votes`)
  - a release checkbox
  - a PHP CLI agent `extras/venue/derby-mirror`, running as a systemd service
    on the venue PC
- **Build:** the existing venue workflow also publishes a mirror image.
- **Infrastructure repo:** a single-replica K3s deployment.

**Tech Stack:** PHP 8 (DerbyNet, plus a CLI agent using PDO SQLite and curl),
bash test scripts in `testing/` (DerbyNet's own style), bats, GitHub Actions
(ghcr), K3s manifests with sops.

**Spec:** `docs/superpowers/specs/2026-11-27-venue-cloud-mirror-design.md`
(on `feature/venue-mirror`). Read it alongside this plan.

## Global Constraints

- **Branches:**
  - fork: `feature/mirror` from `origin/master`
  - infrastructure repo: `derby-mirror` from its `origin/main`
- **Mirror mode** is on when the file `<DERBYNET_CONFIG_DIR or website/local>/mirror-token`
  exists. Its trimmed contents are the shared secret.
- **Endpoints:** the secret is sent in the HTTP header `X-Derby-Mirror-Token`
  (`$_SERVER['HTTP_X_DERBY_MIRROR_TOKEN']`), compared with `hash_equals`. A
  wrong or missing token gets `json_not_authorized()`, and the endpoints also
  require mirror mode.
- `action.php` must **not echo or `record_action()`** any `mirror.*` action or
  its fields: no token or payload in responses or in ActionHistory.
- **Mirror-mode allowlist:**
  - actions: only `vote.cast`, `mirror.put`, `mirror.photo`,
    `mirror.clear-votes`
  - every other action, including `role.login` and `setup.nodata`, gets
    `json_not_authorized()`
  - queries stay readable
- **Mirror-mode permissions** are forced on every request:
  `VIEW_RACE_RESULTS_PERMISSION`, plus `VIEW_AWARDS_PERMISSION` only while
  results are released.
- **Standings routes** require `VIEW_AWARDS_PERMISSION` in mirror mode:
  `standings.php`, `export.php`, `export-json.php`, and `kiosk.php` when the
  page is a standings kiosk.
- **Release switch:** RaceInfo key `mirror-release-results` (boolean), with the
  settings checkbox labelled exactly
  **"Release standings and award winners to the mirror"**. Default off.
- **Mirrored tables (whole-table replace):** `Classes`, `Ranks`, `Partitions`,
  `ConstituentClasses`, `RegistrationInfo`, `Rounds`, `Roster`, `RaceChart`,
  `AwardTypes`, `Awards`, `BallotAwards`. `Awards.racerid` is sent as 0 unless
  `mirror-release-results` is on.
- **RaceInfo:** only allowlisted keys are upserted on the mirror. Start from:
  `balloting`, `ballot_password`, `mirror-release-results`, `scoring`,
  `lane_count`, `unused-lane-mask`, `reverse-lanes`, `name-style`,
  `use-subgroups`, `partition-label`, `supergroup-label`,
  `group-formation-rule`, `ClassID`, `RoundID`, `Heat`, `NowRacingState`,
  `finish-formatting`, `photos-on-now-racing`, `show-racer-photos-rr`,
  `show-car-photos-rr`, `show-cars-on-deck`, `max-runs-per-car`,
  `n-pack-trophies`, `n-den-trophies`, `n-rank-trophies`, `one-trophy-per`,
  `track-length`. Task 4 checks this against what parent pages read. Never
  send directory, timer or replay keys.
- **Venue PC:**
  - agent config `/etc/derby-mirror.conf` (INI: `mirror_url`, `token`,
    `public_url`; mode 0600 root)
  - state in `/var/lib/derby-mirror/`
  - service `derby-mirror.service`
- **Sync timing:** every 2 s. On failure, back off 2 → 4 → 8 → … capped at 30 s,
  then reset after a success.
- **Image:** `ghcr.io/kezarjg/derbynet-mirror:<release tag>`, plus
  `:venue-latest`.
- **K3s:**
  - namespace `apps`, deployment `derbynet`, `replicas: 1`,
    strategy `Recreate`
  - PVC `derbynet-data` mounted with `subPath: mirror` at `/var/lib/derbynet`
  - PHP `session.save_path=/var/lib/derbynet/sessions`
  - host `derbynet.scoutbarn.org` (the existing IngressRoute)
- **No secrets** in the repos except as sops-encrypted files.

## Review Focus

1. **Other routes to standings or winners while unreleased:** the standings
   kiosk, `export*.php`, `query.award.current`, `query.snapshot.get`. A parent
   gets nothing ranked and no winner names. Tests in Tasks 1 and 3.
2. **The mirror restarts empty mid-event** (database deleted): the venue keeps
   every vote, and the agent's next round re-sends every table. Test in Task 5.
3. **A voter changes their vote on the mirror:** the venue ends up with the new
   choices, not both. Test in Task 5.
4. **Wrong or missing token:** endpoints refuse and change nothing, and the
   token never appears in a response or in ActionHistory. Test in Task 2.
5. **Photo `relpath` with `..` or a leading `/`:** refused, and nothing is
   written outside the photo directories. Test in Task 6.

## Test harness (used by every PHP task)

- `testing/mirror-pair.sh start|stop` starts two `php -S` servers from the
  same `website/`:
  - venue on `127.0.0.1:8771`, `DERBYNET_CONFIG_DIR=$T/venue`
  - mirror on `127.0.0.1:8772`, `DERBYNET_CONFIG_DIR=$T/mirror` (with
    `$T/mirror/mirror-token` = `test-token`)

  `$T` is a scratch dir. Each server gets its own SQLite database through
  `action=setup.nodata` with a `connection_string` (done before the token file
  is written). The script exports `VENUE_URL`, `MIRROR_URL` and
  `MIRROR_TOKEN`.
- The mirror tests are `testing/test-mirror-*.sh`, written like the existing
  tests (`source common.sh`, `curl_getj`/`curl_postj`, `check_jfailure`,
  `expect_eq`). Queries return data, not an `outcome`, so check the data with
  `jq`.
- Run a test with:
  `testing/mirror-pair.sh start && testing/test-mirror-<x>.sh; rc=$?; testing/mirror-pair.sh stop; exit $rc`.

---

### Task 1: Mirror mode, the action allowlist, and standings routes

**Files:**
- Create: `website/inc/mirror.inc`
- Create: `testing/mirror-pair.sh`
- Create: `testing/test-mirror-mode.sh`
- Modify: `website/inc/authorize.inc`, `website/action.php`,
  `website/standings.php`, `website/export.php`, `website/export-json.php`,
  `website/kiosk.php`

**Interfaces:**
- Produces, in `inc/mirror.inc`:
  - `mirror_mode(): bool`
  - `mirror_token(): string` (empty when not in mirror mode)
  - `mirror_token_ok(): bool` (true only if mirror mode is on and the header
    matches)
  - `mirror_results_released(): bool` (`read_raceinfo_boolean('mirror-release-results')`
    when a database is available, otherwise false)
  - `mirror_action_allowed(string $action): bool`
  - `MIRROR_ALLOWED_ACTIONS`, the constant list from Global Constraints
- In mirror mode, `authorize.inc` sets `$_SESSION['role']=''` and the forced
  permissions on every request.

- [ ] **Step 1: Write `mirror-pair.sh`,** as described under Test harness.
- [ ] **Step 2: Write the failing `testing/test-mirror-mode.sh`.** Against
  MIRROR_URL:
  - `role.login` as RaceCoordinator → `check_jfailure`
  - `racer.add` → `check_jfailure`
  - `setup.nodata` → `check_jfailure`
  - `standings.php` (`curl -s -o /dev/null -w '%{redirect_url}'`) → contains
    `login.php`
  - `export.php` → contains `login.php`
  - `kiosk.php?page=kiosks/standings.kiosk` → contains `login.php`
  - `query.poll` with `values=racers` → returns JSON (reads allowed)

  Against VENUE_URL: `role.login` as RaceCoordinator → success (the venue is
  unaffected).
- [ ] **Step 3: Run it and confirm it fails** (the login succeeds on the mirror).
- [ ] **Step 4: Implement** `inc/mirror.inc`, the forced permissions in
  `authorize.inc`, the allowlist check in `action.php` (right after `$inc` is
  known, before any include or echo), and the `VIEW_AWARDS` requirement on the
  four standings routes when `mirror_mode()` is on.
- [ ] **Step 5: Run it and confirm it passes.** Also run
  `testing/test-award-permissions.sh $VENUE_URL` to confirm the venue still
  passes.
- [ ] **Step 6: Commit:** `mirror: mirror mode, action allowlist, standings routes gated`

### Task 2: `action.mirror.put` (whole-table replace) and token handling

**Files:**
- Create: `website/ajax/action.mirror.put.inc`
- Create: `testing/test-mirror-put.sh`
- Modify: `website/action.php` (skip the `json_out('action',…)` echo and
  `record_action` for `mirror.*`)

**Interfaces:**
- Consumes: `mirror_token_ok()`.
- Request: POST `action=mirror.put`, field `payload` = JSON
  `{"tables": [{"table": T, "columns": [...], "rows": [[...]...]}...],
    "raceinfo": {key: value...}, "photo_dirs": {"racers": P, "cars": P}}`.
- Behavior:
  - If the schema is missing, create it (`run_sql_script('schema')`, then
    `'update-schema'`) and set the mirror's own `photo-directory` /
    `car-photo-directory` to `/var/lib/derbynet/racers|cars` (from
    `DERBYNET_DATA_DIR`, or the config dir in tests).
  - Inside one transaction, for each table on the allowlist: `DELETE FROM T`,
    then insert the rows, using only columns that exist on the mirror.
  - Rewrite `RegistrationInfo.imagefile` and `carphoto` by swapping the venue's
    `photo_dirs` prefix for the mirror's own directory.
  - Upsert only allowlisted RaceInfo keys.
  - After `BallotAwards`, delete mirror `Votes` whose awardid isn't in it.
  - Never touch `Voters` or `Votes` otherwise.
  - Respond with `json_success()` plus `{"replaced": {T: rowcount}}`.

- [ ] **Step 1: Write the failing `testing/test-mirror-put.sh`:**
  - No header → `check_jfailure`.
  - Wrong header → `check_jfailure`.
  - A correct payload with 2 Classes rows and 1 RegistrationInfo row:
    `query.poll` on the mirror shows the 2 classes. The racer's `imagefile`
    starts with the mirror's racers directory.
  - A second push with 1 Classes row → exactly 1 class.
  - A table outside the allowlist (`Kiosks`) → ignored, so its count is
    unchanged.
  - The response body doesn't contain `test-token` or the payload text.
  - `SELECT COUNT(*) FROM ActionHistory WHERE action LIKE 'mirror%'` (sqlite3
    on the mirror's database) = 0. (Review Focus 4)
  - With a vote seeded for award 2 (insert via `sqlite3` into the mirror's
    database), pushing `BallotAwards` without award 2 → that vote is gone.
- [ ] **Step 2: Run it and confirm it fails.**
- [ ] **Step 3: Implement** the endpoint and the `action.php` exemption.
- [ ] **Step 4: Run it and confirm it passes,** then rerun `test-mirror-mode.sh`.
- [ ] **Step 5: Commit:** `mirror: action.mirror.put whole-table replace`

### Task 3: The release switch

**Files:**
- Modify: `website/settings.php` (the checkbox, beside the ballot settings),
  `website/ajax/action.settings.write.inc` (map `mirror-release-results` with
  type `checkbox`, using the existing `-checkbox` hidden-field convention)
- Create: `testing/test-mirror-release.sh`

**Interfaces:**
- Consumes: `mirror_results_released()` (Task 1), `mirror.put` (Task 2).

- [ ] **Step 1: Write the failing `testing/test-mirror-release.sh`:**
  - Venue, as coordinator: `settings.write` with
    `mirror-release-results=1&mirror-release-results-checkbox=1` → then
    `settings.list` shows `mirror-release-results` true.
  - `settings.php` on the venue contains the exact label text.
  - Mirror: push RaceInfo `mirror-release-results=0` → `standings.php`
    redirects to `login.php`.
  - Push it as `1` → `standings.php` returns 200 with no redirect.
  - Push it as `0` again → `standings.php` redirects again.
  - While unreleased, `query.award.current` and `query.snapshot.get` contain
    no racer names for awards. (Review Focus 1)
- [ ] **Step 2: Run it and confirm it fails.**
- [ ] **Step 3: Implement** the checkbox and the mapping.
- [ ] **Step 4: Run it and confirm it passes.**
- [ ] **Step 5: Commit:** `mirror: release switch for standings and award winners`

### Task 4: Agent, part 1: push changed tables

**Files:**
- Create: `extras/venue/derby-mirror` (PHP CLI, `#!/usr/bin/env php`, mode
  0755)
- Create: `testing/test-mirror-sync.sh`

**Interfaces:**
- Consumes: the `mirror.put` wire format (Task 2).
- Produces:
  - **CLI:**
    - `derby-mirror` (loop)
    - `derby-mirror --once` (one round, exit 0 on success)
    - `derby-mirror --status`
    - `derby-mirror --config FILE` (default `/etc/derby-mirror.conf`)
  - **Config INI keys:** `mirror_url`, `token`, `public_url`,
    `venue_config_dir` (default `/var/www/html/derbynet/local`), `state_dir`
    (default `/var/lib/derby-mirror`)
  - **Opening the venue database:** include `<venue_config_dir>/config-database.inc`,
    which yields `$db`, read-only by convention.
  - `table_signature(PDO $db, string $table): string` = row count, max(first
    column) and md5 of the rows as JSON
  - `build_payload(PDO $db, array $changed): array`. It blanks
    `Awards.racerid` unless released, and adds the RaceInfo allowlist and
    `photo_dirs`.
  - The last acknowledged signatures are stored in `state_dir/signatures.json`.
  - A `--force-all` flag clears them.
- Check the RaceInfo allowlist: `grep -ho "read_raceinfo[_a-z]*('[^']*'" website/*.php website/inc/*.inc website/kiosks/*.kiosk`.
  Add any key read by the parent-facing pages (index, ondeck, racer-results,
  standings, vote, photo pages, kiosks) that's missing from Global
  Constraints, and never a directory, timer or replay key. Record what you
  added in the commit message.

- [ ] **Step 1: Write the failing `testing/test-mirror-sync.sh`,** part 1:
  - Venue: `reset-database.sh` and `import-roster.sh`, plus one award with
    `racerid` set (`award.import` with `carnumber`).
  - Write the agent config pointing at MIRROR_URL with the venue's config dir.
  - Run `derby-mirror --once` → exit 0.
  - The mirror's racer count (`query.poll` racers) equals the venue's.
  - Mirror `Awards.racerid` = 0, checked with sqlite3.
  - A second `--once` with nothing changed sends no tables: the agent's
    `--status` reports 0 tables sent in the last round.
  - Change one racer's name at the venue → the next `--once` sends only
    `RegistrationInfo`.
  - Set `mirror-release-results=1` at the venue → the next `--once` shows the
    real `racerid` on the mirror.
- [ ] **Step 2: Run it and confirm it fails.**
- [ ] **Step 3: Implement** the CLI, the signatures, the payload and the loop
  with backoff. Loop failures are logged to stderr (journal), never fatal.
- [ ] **Step 4: Run it and confirm it passes.**
- [ ] **Step 5: Commit:** `mirror: derby-mirror agent pushes changed tables`

### Task 5: Agent, part 2: pull votes, clear votes, venue vote redirect

**Files:**
- Create: `website/ajax/query.mirror.votes.inc`,
  `website/ajax/action.mirror.clear-votes.inc`
- Modify: `extras/venue/derby-mirror`, `website/vote.php`
- Extend: `testing/test-mirror-sync.sh`

**Interfaces:**
- `query.mirror.votes` (token header) →
  `{"voters": [{"identifier","when_cast"}], "votes": [{"identifier","awardid","racerid"}]}`
- `action.mirror.clear-votes` (token header) deletes all mirror `Votes` and
  `Voters`.
- **Agent, each round after the push:**
  - Pull the votes.
  - For each mirror voter, find or create the venue `Voters` row by
    `identifier`.
  - For each (voter, award) present on the mirror, **replace** the venue's
    votes for that pair with the mirror's set.
  - Never delete a venue vote because it's missing from the mirror.
  - Write venue RaceInfo `mirror-public-url` from config `public_url`.
- `derby-mirror --clear-votes`: mirror first (`mirror.clear-votes`), then the
  venue `DELETE FROM Votes; DELETE FROM Voters`. It stops before touching the
  venue if the mirror call fails.
- `vote.php`: if not in mirror mode and `mirror-public-url` is set, redirect
  (302) to `<mirror-public-url>/vote.php`.

- [ ] **Step 1: Extend the test (failing):**
  - Open balloting at the venue (`ballot.open`) and run `--once`.
  - Cast a vote on the mirror as a fresh session (its own cookie jar).
  - `--once` → venue `Votes` has that vote.
  - The same mirror session re-votes a different racer for the same award →
    after `--once`, the venue has only the new racer for that voter and award.
    (Review Focus 3)
  - Delete the mirror database file and re-create it empty → `--once
    --force-all` re-pushes everything, and the venue's vote count is
    unchanged. (Review Focus 2)
  - `--clear-votes` → mirror and venue both have 0 votes.
  - Venue `vote.php` redirects to the configured public URL.
  - Backstop from the spec: insert a venue vote for an award that isn't in
    `BallotAwards` → the venue's `ballot.results` (as RaceCrew) doesn't count
    it. If `vote_tabulations()` already joins `BallotAwards`, this passes
    unchanged; record that in the commit message.
  - `query.mirror.votes` without the token → `check_jfailure`.
- [ ] **Step 2: Run it and confirm it fails.**
- [ ] **Step 3: Implement** the two endpoints, the agent's vote pull and
  `--clear-votes`, and the `vote.php` redirect.
- [ ] **Step 4: Run it and confirm it passes.** Also run
  `testing/test-balloting.sh $VENUE_URL`.
- [ ] **Step 5: Commit:** `mirror: votes flow back to the venue; clear-votes; venue vote redirect`

### Task 6: Agent, part 3: photos

**Files:**
- Create: `website/ajax/action.mirror.photo.inc`
- Modify: `extras/venue/derby-mirror`
- Extend: `testing/test-mirror-sync.sh`

**Interfaces:**
- `action.mirror.photo` (token header), multipart: `kind` = `racers`|`cars`,
  `relpath` (relative to that photo directory, may include render subdirs
  like `0-cropped/x.jpg`), and `file`.
  - It rejects a `relpath` that's empty, absolute, or contains `..` or a NUL.
  - It writes atomically (temp file, then rename) under the mirror's directory
    for that kind.
- **Agent:** walks the venue's `photo-directory` and `car-photo-directory`
  recursively. It uploads files whose (relpath, size, mtime) differ from
  `state_dir/photos.json`, and records each one only after a successful
  upload.

- [ ] **Step 1: Extend the test (failing):**
  - Put a JPEG in the venue racers directory under `0-cropped/` and assign it
    to a racer (`photo.assign`, or update `imagefile` directly).
  - `--once` → the mirror's racer photo URL returns 200 with
    `Content-Type: image/jpeg`.
  - `relpath=../evil.jpg` → `check_jfailure`, and no file exists outside the
    photo directories. (Review Focus 5)
  - A second `--once` uploads 0 photos (from `--status`).
- [ ] **Step 2: Run it and confirm it fails.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run it and confirm it passes.**
- [ ] **Step 5: Commit:** `mirror: photos sync to the mirror`

### Task 7: Packaging on the venue PC

**Files:**
- Modify: `extras/venue/derby-bootstrap` (install the `derby-mirror` asset and
  write `derby-mirror.service`)
- Modify: `extras/venue/derby-update` (self-update also refreshes
  `derby-mirror` and restarts the service if it changed)
- Modify: `.github/workflows/venue-server-deb.yml` (publish the `derby-mirror`
  asset)
- Modify: `extras/venue/tests/*.bats`, `extras/venue/README.md`

**Interfaces:**
- `write_mirror_service` writes `$DERBY_SYSTEMD/derby-mirror.service` with:
  - `ExecStart=/usr/local/sbin/derby-mirror`
  - `ConditionPathExists=/etc/derby-mirror.conf`
  - `Restart=always`, `RestartSec=5`
  - `After=network-online.target nginx.service`
  - `User=root`, because it reads the root-only config and writes the venue
    database
  - `WantedBy=multi-user.target`
- The service stays inactive until the config exists.

- [ ] **Step 1: Write failing bats tests:**
  - The unit has exactly those lines.
  - `self_update` refreshes `derby-mirror` and calls
    `systemctl try-restart derby-mirror` when its content changed (stubs).
- [ ] **Step 2: Run them and confirm they fail.**
- [ ] **Step 3: Implement,** add the asset to the workflow's `out/` copy step,
  and update the README.
- [ ] **Step 4: Verify:**
  `bats extras/venue/tests && shellcheck extras/venue/derby-update extras/venue/derby-bootstrap && php -l extras/venue/derby-mirror && actionlint .github/workflows/venue-server-deb.yml`
- [ ] **Step 5: Commit:** `mirror: install and update derby-mirror on the venue PC`

### Task 8: Mirror image in the workflow

**Files:**
- Modify: `.github/workflows/venue-server-deb.yml`, adding job `image`
  (`needs: build`, `permissions: packages: write`)

**Interfaces:**
- Builds `installer/docker/Dockerfile` at the same commit and pushes
  `ghcr.io/kezarjg/derbynet-mirror:<release tag>` and `:venue-latest`. On a
  manual run it pushes only the tag.

- [ ] **Step 1: Add the job** (login `docker/login-action` with
  `GITHUB_TOKEN`, then `docker build` and `docker push`). The tag comes from
  the build job's `tag` output.
- [ ] **Step 2: Lint** with actionlint (expect no output) and commit:
  `mirror: publish the mirror image to ghcr`.
- [ ] **Step 3: Live.** **Ask the user**, then merge into `master` and
  `venue`. Expect the release and
  `docker manifest inspect ghcr.io/kezarjg/derbynet-mirror:<tag>` to succeed.
  Then make the package public in the GitHub UI (ask the user) so K3s can
  pull it without credentials.

### Task 9: K3s deployment (infrastructure repo)

**Files (infrastructure repo, branch `derby-mirror`):**
- Modify: `slate-hill/configs/k3s/apps/derbynet/deployment.yaml`
- Create: `slate-hill/configs/k3s/apps/derbynet/configmap.yaml`
  (`config-database.inc` → `sqlite:/var/lib/derbynet/mirror.sqlite3`;
  `config-roles.inc` with only the `''` role = `VIEW_RACE_RESULTS_PERMISSION`;
  `99-mirror.ini` with `session.save_path=/var/lib/derbynet/sessions`)
- Create: `slate-hill/configs/k3s/apps/derbynet/secret-mirror-token.sops.yaml`

**Interfaces:**
- Image `ghcr.io/kezarjg/derbynet-mirror:<tag>`.
- **Mounts:**
  - the PVC with `subPath: mirror` at `/var/lib/derbynet`
  - the ConfigMap files with `subPath` at `/var/lib/derbynet/config-database.inc`
    and `/var/lib/derbynet/config-roles.inc`
  - the ini at `/etc/php84/conf.d/99-mirror.ini`
  - the Secret key `token` at `/var/lib/derbynet/mirror-token`
- An initContainer creates `sessions/`, `racers/` and `cars/` on the volume.
- `replicas: 1`, `strategy: Recreate`. It's committed at `replicas: 0` and
  scaled up only for tests and race day.

- [ ] **Step 1: Generate the token** (`openssl rand -hex 32`), sops-encrypt it
  per `.sops.yaml`, and write it to the venue PC's `/etc/derby-mirror.conf`
  (0600 root) with `mirror_url=https://derbynet.scoutbarn.org` and
  `public_url=https://derbynet.scoutbarn.org`.
- [ ] **Step 2: Validate:** `kubectl apply --dry-run=server -f` on each
  manifest. Expect no errors.
- [ ] **Step 3: Live, after asking the user:**
  1. apply and scale to 1
  2. `systemctl start derby-mirror` on the venue PC
  3. from devbox: `curl -s https://derbynet.scoutbarn.org/action.php?query=poll\&values=classes`
     lists Lion…AOL within 10 s
  4. a test vote reaches the venue
  5. `role.login` on the mirror is refused
  6. `standings.php` redirects to login

  Then scale back to 0 and stop the agent.
- [ ] **Step 4: Commit** the infrastructure branch; push after asking the user.

### Task 10: Handoff

- [ ] Update `docs/superpowers/specs/2026-11-28-next-race-handoff.md` (on
  `feature/venue-mirror`) with:
  - how to switch the mirror on and off (scale command, and
    `systemctl start|stop derby-mirror`)
  - where the token lives
  - the release checkbox
  - `derby-mirror --clear-votes`

  Commit.
