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
  - Claude's proposal, not yet agreed: Claude reaches the router over SSH. The
    stock firmware runs an SSH server and the login is root. Use key login:
    install this machine's public key on the router and keep password login
    as a fallback.
  - At the venue, the venue PC acts as the jump host. It runs an outbound-only
    VPN (for example Tailscale), and Claude SSHes through it to the router on
    the LAN. This keeps the mirror design's rule that nothing at the venue
    accepts inbound connections from the internet, and the same path lets
    Claude check the venue PC, DerbyNet and the recorder. Running the VPN on
    the venue PC rather than the router avoids the AR750's small flash and old
    firmware.
  - Not yet decided: where Claude's machine sits relative to the router during
    testing at home, and whether the school filter allows the VPN. If it
    doesn't, use the phone tether.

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
