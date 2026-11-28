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
- The user's own router. The uplink is school Wi-Fi (web filter), with a phone
  tether as failover.
- Camera ordered: ELP-U3GS0234C-TIB2812 (AR0234 global shutter, 2.8-12mm). Due
  2026-12-01. Returnable until 2027-01-31.
- A flicker-free LED video panel for light.
- onn Google TV sticks as the displays.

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
