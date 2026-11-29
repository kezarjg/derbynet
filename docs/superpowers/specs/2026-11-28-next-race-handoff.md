# Next-race architecture: where we left off

Date: 2026-11-28
Branch: `feature/venue-mirror` (design docs only, no code yet)

## Designs awaiting approval

1. `2026-11-27-venue-cloud-mirror-design.md`: DerbyNet runs at the venue
   (SQLite), with a live read+vote mirror on the Docker Swarm (MySQL). Approach B
   chosen.
2. `2026-11-27-replay-recorder-design.md`: a recorder service on the venue PC
   cuts a 120 fps MP4 per heat, and `replay.php` plays it as an overlay on the
   kiosk page. Approach A chosen. Clips stay off the mirror.

Each lists "Calls made by Claude" for the user to check. Once a design is
approved, the next step is an implementation plan (superpowers:writing-plans).

## Agreed order of work

1. The permission fix for `query.ballot.results` and `query.award.list`. This
   is a separate small change and a good upstream candidate.
2. Test `feature/mysql-schema` end to end on MySQL (setup, racers, schedule,
   results, standings, voting). This is a prerequisite for the mirror.
3. Implement the mirror.
4. Implement the replay recorder.
5. Brainstorm the onn Google TV kiosk app (auto-launch, auto-connect, driven
   from the coordinator's station).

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

- **Router:** GL.iNet GL-AR750 (Creta). Keep the stock GL.iNet firmware
  (OpenWrt underneath, with LuCI under Advanced settings). Don't switch to
  plain OpenWrt unless stock can't do something needed.
- **Load:** about 6–12 devices: the venue PC, 1–2 coordinator laptops, onn
  sticks, and maybe a check-in laptop. Parents use their own phone data to
  reach the Swarm mirror and never join this network.
- **Wire the venue PC** to a LAN port. Displays and laptops use Wi-Fi.
- **The network is private,** with a password that isn't shared with parents.
- **To check before race day:**
  - Update to the newest stock firmware for the AR750.
  - Check whether it offers automatic multi-WAN failover. If not, install
    `mwan3` through LuCI, or switch to the phone by hand. Racing doesn't depend
    on the uplink.
  - Test Wi-Fi range to the onn sticks in the actual room. If it's weak, add an
    access point plugged into a LAN port.
  - Test that the school web filter lets the router reach the Swarm mirror over
    HTTPS. If it doesn't, ask school IT to allow the domain, or use the phone
    tether as the main uplink.
- **Requirement (user, 2026-11-29): Claude must be able to reach the router for
  diagnosis and testing.**
  - Claude's machine (`devbox`) is on kezarnet, the user's Tailscale network.
    kezarnet runs on a self-hosted Headscale server at `headscale.kezarnet.com`
    and spans the user's home and the scout barn.
  - **The user owns two GL-AR750s. Don't confuse them.** Identify each one by
    the MAC address on its bottom label, never by its tailnet name alone.
    Record which MAC is the venue router here once known, and give that
    router's hostname and tailnet node a distinct name (proposed:
    `ar750-derby`), plus a physical label.
  - **One of the AR750s is already a node on kezarnet** (`ar750-travel`, 100.64.0.1).
    It was last seen about 196 days before 2026-11-29, so Tailscale has run on
    it before. Plan: power on the venue unit and check whether it is that node (compare MACs). If its node key has
    expired, re-authorise it on Headscale. Then Claude reaches it over SSH at
    its tailnet address from anywhere, at home or at the venue. Use key login
    with `devbox`'s key, and keep password login as a fallback.
  - Backup path: the venue PC also joins kezarnet, so Claude can reach the PC
    (DerbyNet, timer, recorder) and, through it, the router on the LAN. Both
    paths are outbound-only, so the mirror design's rule (nothing at the venue
    accepts inbound connections) still holds.
  - Risk: the school web filter may block the Headscale server or Tailscale's
    relays. Test this along with the mirror's reachability. The phone tether is
    the fallback.
  - Check that Tailscale on the AR750 survives a firmware update. Its flash is
    small, so the update may wipe it.

## Open items

- When the camera arrives: run `v4l2-ctl --list-formats-ext` and a throwaway
  test that records at each frame rate and plays back slowed.
- Not yet known: whether last year's deployment ran on MySQL. Check
  `local/config-database.inc` on the Swarm deployment.
- Branch cleanup is undecided:
  - Does `feature/race-simulator-v2` include the car-number fix from
    `testing/race-simulator`?
  - Should `testing/race-simulator`, `testing/simulator-with-skipback` and
    `python-timer-module` be deleted?
- The `replay-dynamic-skipback` branch needs rebasing onto master. There is one
  conflicting hunk, in `action.timer-message.inc`.
