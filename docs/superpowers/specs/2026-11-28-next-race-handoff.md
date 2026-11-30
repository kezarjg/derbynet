# Next-race architecture: where we left off

Date: 2026-11-28
Branch: `feature/venue-mirror` (design docs and plan; the mirror code is merged into the fork's master)
Last updated: 2026-11-30

## Designs awaiting approval

1. `2026-11-27-venue-cloud-mirror-design.md`: DerbyNet runs at the venue
   (SQLite), with a live read+vote mirror on K3s at Slate Hill (also SQLite;
   the hosted DerbyNet moved from Swarm to K3s on 2026-02-23). Approach B
   chosen.
2. `2026-11-27-replay-recorder-design.md`: a recorder service on the venue PC
   cuts a 120 fps MP4 per heat, and `replay.php` plays it as an overlay on the
   kiosk page. Approach A chosen. Clips stay off the mirror.

Each lists "Calls made by Claude" for the user to check. Once a design is
approved, the next step is an implementation plan (superpowers:writing-plans).

## Agreed order of work

1. ~~The permission fix~~ **done 2026-11-29:** fork PR #2, live on the venue
   PC. Upstream issue drafted (`~/uploads/derbynet-upstream-issue.md`); the
   user posts it.
2. ~~Build DerbyNet on the venue PC~~ **done 2026-11-29:** see "DerbyNet on
   the venue PC".
3. ~~Implement the mirror~~ **done 2026-11-30:** implemented and live-tested
   (see "The venue cloud mirror"). Still pending: the final review fixes,
   pushing the infrastructure branch `derby-mirror`, and a test on the school
   network.
4. **Next:** implement the replay recorder.
5. Brainstorm the onn Google TV kiosk app (auto-launch, auto-connect, driven
   from the coordinator's station).

## Built so far (2026-11-29)

All records are in the infrastructure repo, branch `derby-router`:
`shared/configs/openwrt-derby-router/` and `shared/configs/derby-venue-pc/`.

- **Derby router:** the PortableNet GL-AR750 on OpenWrt 24.10.5. Its AP is
  `DerbyNet` (2.4 GHz). Uplinks are wired WAN, then Kezarnet, then the `Vivo X`
  phone hotspot, and failover has been tested.
- **Venue PC:** Dell Inspiron 3050 Micro (J1800, 2 GB, 32 GB SSD, one USB 3
  port).
  - Fresh Debian 13, hostname `derby-venue`, at `172.20.102.10` (reserved on
    the router).
  - On kezarnet as `100.64.0.7` with `tag:derby`. It can be reached but can't
    initiate connections.
  - The router is reachable through it.
  - Tested in the venue layout (router WAN unplugged, uplink over Wi-Fi): all
    of it came up on its own about 4.5 minutes after power-on.
- **Last year's venue box** is the same Dell. It was backed up before the wipe
  to devbox `~/backups/derby-venue-pc-2026-01/` (timer config
  `/etc/derbynet.conf`, headless-camera code, ctl scripts).
- **RAM upgrade** (DDR3L-1600 SO-DIMM, 8 GB) is on hold until the camera test
  with real footage. A synthetic test made a clip from 8 s of 720p120 in about
  9 s, so expect about 5–7 s for a real clip.

## DerbyNet on the venue PC (2026-11-29)

- Installed by `derby-bootstrap` from the fork's GitHub releases (design
  `2026-11-29-venue-build-and-update-design.md`, code on branch
  `feature/venue-deploy` in `extras/venue/`, README `extras/venue/README.md`).
- Server `derbynet-server` 11.0-1880+kezar.88e9545 (the restore/backup review fixes, the permission fix, and setup files kept across installs). Timer `derbynet-timer`
  11.0-1859 from derbynet.org. The apt pin was verified: derbynet.org's server
  sits at priority -1.
- `derbynet-timer.service` (user `derbytimer`, dialout) is enabled. It retries
  until DerbyNet's setup is done.
- Proven live: an upgrade from 1870 to 1873 (with a backup), a no-op update,
  and `--rollback` to 1870 with the data byte-identical, then back to 1873.
- **Events on the box (2026-11-29):** `2026/Pack166` is last year's full race,
  copied from the Slate Hill K3s volume, as a reference/test event.
  `2027/Pack166` is a new event built from it: classes, rounds, award types,
  awards (no winners), scenes, timer settings and display/scoring/replay
  settings, with racers, results, votes and kiosk registrations cleared. The
  custom kiosks `scout-oath` and `scout-law` are in
  `/var/www/html/derbynet/local/kiosks`. Last year's `config-roles.inc` was
  deliberately not carried over (old passwords). Devbox copy:
  `~/backups/slate-hill-derbynet-2026/`.
- **Next on the box:** run DerbyNet's setup at `http://100.64.0.7/derbynet/`
  choose the existing `2027/Pack166` event, set new role passwords, and add the Timer password to `/etc/derbynet.conf` if one is set.
- To release a build: merge into `venue` and push. On the box, run
  `sudo derby-update`.

## The venue cloud mirror (2026-11-30)

The mirror is a public read-only copy of DerbyNet at
`derbynet.scoutbarn.org`, fed by an agent on the venue PC.

- **Code:** merged into the fork's master (PRs #4-#7) and released. The venue
  PC runs `derbynet-server` 11.0-1900+kezar.6013162. Mirror image:
  `ghcr.io/kezarjg/derbynet-mirror:venue-1900-6013162` (public). Its Dockerfile
  is pinned to `alpine:3.23` because that release's default PHP is 8.4.
- **K3s:** infrastructure repo, branch `derby-mirror` (commits ca687f9 and
  c25aa40, **not pushed yet**). Files are in
  `slate-hill/configs/k3s/apps/derbynet/`: `deployment.yaml`,
  `configmap.yaml` and `secret-mirror-token.sops.yaml`. The Deployment is
  committed at replicas 0. Mirror data lives in the `mirror/` subfolder of the
  PVC `derbynet-data`. Last year's events at the volume root are untouched.
- **Final review fixes (2026-11-30, not yet released or applied):** fork
  branch `feature/mirror`, infrastructure branch `derby-mirror`. The mirror
  now answers only the public queries and pages; the agent runs as the
  `derbymirror` user, recovers by itself from an empty mirror or a venue event
  switch, and photos no longer hold up results. After releasing: re-run
  `derby-bootstrap` on the venue PC (new user and unit; it makes
  `/etc/derby-mirror.conf` `0640 root:derbymirror`), apply the ConfigMap and
  Deployment and roll out the new mirror image. Details:
  `.superpowers/sdd/2026-11-29-venue-cloud-mirror/final-fix-report.md` in the
  fork worktree.
- **Switch the mirror on for race day:**
  1. `kubectl --context sh-k3s -n apps scale deploy/derbynet --replicas=1`
  2. On the venue PC: `sudo systemctl enable --now derby-mirror`
- **Switch it off afterwards:** `sudo systemctl disable --now derby-mirror`
  (`derby-bootstrap` enables the unit, so a plain `stop` would start it again
  at the next boot), then scale the Deployment to 0.
- **If the mirror loses its data** (pod rescheduled onto an empty volume,
  database deleted): nothing to do. The mirror's database gets a new random
  instance id when the agent's next push rebuilds it; the agent sees the id
  change and sends every table and photo again within a few rounds (photos at
  about 3 s per round). Votes already at the venue are kept. Only if that
  doesn't happen (check `sudo derby-mirror --status` and
  `journalctl -u derby-mirror`) run
  `sudo -u derbymirror derby-mirror --once --force-all`.
- **Applying manifests:** applying the whole `deployment.yaml` re-applies the
  PVC and prints an immutable-field error (existing drift). Apply the
  Deployment, ConfigMap and Secret documents, or ignore that one error.
  ConfigMap and Secret changes need
  `kubectl -n apps rollout restart deploy/derbynet`, because subPath mounts
  don't update on their own.
- **Token:** sops-encrypted in the infrastructure repo
  (`secret-mirror-token.sops.yaml`). On the venue PC it is in
  `/etc/derby-mirror.conf` (keys `mirror_url`, `public_url`, `token`, all
  quoted; 0600 root today, `0640 root:derbymirror` once `derby-bootstrap` is
  re-run with the fixes).
- **Vote redirect:** while the agent runs, the venue's `vote.php` redirects to
  the mirror (RaceInfo key `mirror-public-url`, written by the agent). If the
  mirror is off but that key remains, the venue's vote page redirects to an
  unavailable site. Delete the key, or start the agent.
- **Release standings:** the DerbyNet settings page has a checkbox, "Release
  standings and award winners to the mirror". Tick it after the awards
  ceremony. Unticking hides them again within seconds.
- **Clear votes** (for example after a rehearsal): `sudo derby-mirror
  --clear-votes` on the venue PC. It clears the mirror first, then the venue,
  and waits up to 60 s for the agent's lock (a running sync).
- **Status and logs:** `sudo derby-mirror --status`;
  `journalctl -u derby-mirror`. `--status` shows `state` (`running` from the
  moment the agent starts and during each round, then `ok` or `failing`),
  `started`, `last_attempt`, the last round's `ok`/`error`/`tables_sent`, and
  the photo step separately (`photos_sent`, `photos_pending`,
  `photos_given_up`, `photo_error`). Photo errors never make `ok` false. It
  says "never run" only if the agent has never started.
- **Live test 2026-11-30 passed:** pages served, data synced in seconds,
  standings hidden, logins and tokenless sync refused, 235 photos uploaded
  (about 2 per second), and a vote on the mirror reached the venue. All test
  changes were reverted.
- **Before race day:** the venue's DerbyNet was switched to the `2026/Pack166`
  event at 16:11 on 2026-11-29, through setup (not by Claude). Switch it back to
  `2027/Pack166` in `setup.php`. The mirror shows whichever event the venue runs.
  The agent only detects an event switch if it has already seen the previous
  event (check_venue_database records the identity the first time it runs).
  The new agent has not run since the venue went to `2026/Pack166`, so if it
  first runs after the venue is switched back to `2027/Pack166` (likely), it
  won't see a switch and the mirror's old 2026 votes stay. Run
  `sudo derby-mirror --clear-votes` once before opening voting on race day (or
  run the agent once before switching back, so it sees both events). After
  that, a later switch is noticed on the next round: it logs
  `VENUE DATABASE CHANGED`, clears the mirror's votes, and sends the new event
  in full, tables and photos.
- **Open items from the live test:** fixed in the final review wave (photo
  budget per round; backup busy timeout with a retry; backups staged on the
  backup disk after a free-space check; restore stops the agent and php-fpm).

## Upstream contributions (2026-11-29)

- **Debian `prerm` deleted the user's setup on every upgrade:** upstream PR
  opened by the user from `fix/debian-prerm-keep-setup-on-upgrade`.
  `derby-update` already works around it (fork PR #3, `install_deb` keeps
  `config-database.inc` and `config-roles.inc`).
- Vote/award permission issue: text in `~/uploads/derbynet-upstream-issue.md`.
- Small extra, not reported: `ant dist.debian` silently makes no `.deb` when
  the git branch name contains `/` (`ar` writes into a missing directory).

## Hardware decided

- Headless Linux venue PC at the finish line on battery: server, timer and
  recorder.
- Router: the user's GL.iNet **GL-AR750 (Creta)** travel router. Its uplink is
  school Wi-Fi (web filter) in repeater mode, with a USB phone tether as
  failover. See **Venue network** below.
- Camera ordered: ELP-U3GS0234C-TIB2812 (AR0234 global shutter, 2.8-12mm). Due
  2026-12-01. Returnable until 2027-01-31.
- A flicker-free LED video panel for light.
- onn Google TV sticks as the displays.

## Venue network

- **Router:** the **PortableNet GL-AR750** (decided 2026-11-29). **Flashed
  2026-11-29** with OpenWrt 24.10.5, hostname `derby-router`. MACs: WAN
  94:83:c4:14:54:1a, LAN 94:83:c4:14:54:1b. Claude reaches it over SSH (key
  `derby-router`, port 2222) while its WAN is on Old Stone's Trusted network.
  Its config and image notes are in the infrastructure repo at
  `shared/configs/openwrt-derby-router/`. It becomes
  dedicated derby hardware. The travel unit stays for travel. See below for
  how to tell them apart.
- **Proposed setup (Claude's proposal, not yet agreed):** flash vanilla OpenWrt
  24.10.5 and rebuild from the travel unit's tested recipe
  (`infrastructure/shared/configs/openwrt-travel-router/README.md`): travelmate
  for the school Wi-Fi, a USB hotspot fallback, 5 GHz AP disabled and SSH on
  port 2222. Give it its own hostname, SSID and LAN subnet (for example
  `172.20.102.0/24`) so it can't be confused with the travel unit. Keep its
  config snapshots in the infrastructure repo alongside the travel unit's.
- **First contact (Claude's proposal):** `jgk-laptop-travel` is online on
  kezarnet and advertises `192.168.1.0/24` as a subnet router. If that laptop
  joins `PortableNet-5G`, Claude can reach the router's LAN over the tailnet,
  as long as the router's LAN is `192.168.1.0/24`, or the laptop's advertised
  route is changed to match it and approved on Headscale.
- **Load:** about 6–12 devices: the venue PC, 1–2 coordinator laptops, onn
  sticks, and maybe a check-in laptop. Parents use their own phone data to
  reach the mirror and never join this network.
- **Wire the venue PC** to a LAN port. Displays and laptops use Wi-Fi.
- **The network is private,** with a password that isn't shared with parents.
- **To check before race day:**
  - Update to the newest stock firmware for the AR750.
  - Check whether it offers automatic multi-WAN failover. If not, install
    `mwan3` through LuCI, or switch to the phone by hand. Racing doesn't depend
    on the uplink.
  - Test Wi-Fi range to the onn sticks in the actual room. If it's weak, add an
    access point plugged into a LAN port.
  - Test that the school web filter lets the router reach the mirror over
    HTTPS. If it doesn't, ask school IT to allow the domain, or use the phone
    tether as the main uplink.
- **Requirement (user, 2026-11-29): Claude must be able to reach the router for
  diagnosis and testing.**
- **The two AR750s. Don't confuse them.** Found in the user's infrastructure
  repo on 2026-11-29:
  - **"Travel" unit:**
    - Runs vanilla OpenWrt 24.10.5. Its SSID is `GL-AR750-1d8`, on 2.4 GHz
      only. The 5 GHz AP is disabled on purpose: the ath10k firmware crashes
      when it runs AP and STA together.
    - Its LAN is `172.20.101.0/24`, with SSH on port 2222. The key is
      `shared/ssh-keys/openwrt-travel-router` in the infrastructure repo.
    - It already does what the venue needs: travelmate joins venue Wi-Fi,
      with wired WAN preferred and an AT&T USB hotspot as automatic fallback
      (metric 25).
    - Documented in the infrastructure repo at
      `shared/configs/openwrt-travel-router/README.md`.
    - **Tailscale on this router was tried and reverted (2026-05-16).** It ran
      out of memory and became unresponsive (128 MB RAM, single-core MIPS).
      The `ar750-travel` node on kezarnet is a stale leftover from that
      attempt. Don't plan on running Tailscale on either AR750.
  - **"PortableNet" unit:** broadcasts `PortableNet-5G`, which looks like
    stock GL.iNet firmware. An archived Old Stone inventory lists it at
    `192.168.3.26` on the Media VLAN, marked offline. It was powered on at Old
    Stone on 2026-11-29 but didn't answer at that address.
  - Tell them apart by SSID and by the MAC on the bottom label. Once the venue
    unit is chosen, give it a distinct hostname and a physical label.
- **Access plan (revised):**
  - At the venue, the **venue PC is the jump host.** It joins kezarnet
    (Tailscale, outbound-only), and Claude reaches the router through it over
    the LAN. This keeps the mirror design's rule that nothing accepts inbound
    connections.
  - At home, Claude reaches the router through its WAN side on the home
    network, as the travel unit's README already describes.
  - Risk: the school web filter may block Headscale or Tailscale's relays.
    Test that along with the mirror. The phone/hotspot tether is the fallback.

## Timer decisions (2026-11-29)

- The timer stays on the official `derbynet-timer` apt package (Java
  `derby-timer.jar`). The server will be built from the fork as a `.deb` with a
  `+kezar` version suffix.
- `timer-connection-timeouts` is upstream PR #403 (open, unreviewed). It
  matters less now that the server is local. It isn't carried for now. If it's
  ever used, drop its debug-logging commit (ea84d9bb).

## Open items

- When the camera arrives: run `v4l2-ctl --list-formats-ext` and a throwaway
  test that records at each frame rate and plays back slowed.
- Answered 2026-11-29: last year's race ran on **SQLite**, not MySQL (checked on
  the K3s volume `derbynet-data`). The mirror stays on SQLite until a real
  problem appears. `feature/mysql-schema` is now only a fallback.
- Branch cleanup is undecided:
  - Does `feature/race-simulator-v2` include the car-number fix from
    `testing/race-simulator`?
  - Should `testing/race-simulator` and `testing/simulator-with-skipback` be
    deleted? (`python-timer-module` was empty and was deleted 2026-11-29.)
- The `replay-dynamic-skipback` branch needs rebasing onto master. There is one
  conflicting hunk, in `action.timer-message.inc`.
