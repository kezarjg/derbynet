# Venue server with live cloud mirror — design

Date: 2026-11-27
Status: draft, awaiting approval (updated 2026-11-29: mirror on K3s, SQLite)

## Why

At the last derby, DerbyNet ran on a Docker Swarm away from the venue, and the
headless timer reached it over the internet. Venue network drops and the Swarm
rescheduling the server container left the timer stuck with nobody nearby to
restart it (see upstream PR #403). Everything at the venue depended on that
internet link.

For the next race, DerbyNet itself runs **at the venue**, so racing doesn't
depend on the internet. A **mirror on the user's cluster** lets parents follow
along live on their phones and vote for design awards on race day. The hosted
DerbyNet moved from the Swarm to **K3s at Slate Hill** on 2026-02-23
(`slate-hill/configs/k3s/apps/derbynet/` in the infrastructure repo:
`derbynet.scoutbarn.org`, upstream image `jeffpiazza/derbynet_server:v11.0`,
data on the NFS PVC `derbynet-data`, currently scaled to 0). The mirror runs
there.

## Goals

- Racing (timer, replay, check-in, coordinator, room displays) keeps working
  with no internet at the venue.
- Parents open a public URL on the mirror and see racers, car photos, the
  schedule, heat results and standings **within a few seconds** of the venue
  displays.
- Parents can vote on the mirror on race day. The venue tallies votes and
  presents the awards.
- When the internet drops and comes back, the mirror catches up and votes reach
  the venue, with nobody stepping in.

## Non-goals

- Replay video on parents' phones.
- Voting before race day (decided: race day only).
- Any editing on the mirror other than voting: no check-in, no admin, no
  timer.
- Contributing this upstream (it may happen later, but it doesn't shape this
  design).
- Showing award winners on the mirror. Awards are presented in the room.
- Fixing DerbyNet's public read access to vote counts and award winners. That's
  a separate fix (see **Depends on**).

## Anti-goals (failure even if it "works")

- The mirror ever changes racing data at the venue other than votes.
- A sync step wipes, duplicates or loses votes.
- A sync problem disrupts racing at the venue (slows heats, blocks the timer,
  or needs an operator's attention).
- The venue machine has to accept inbound connections from the internet.

## Constraints and findings from the code

- The existing snapshot import (`website/ajax/action.snapshot.put.inc`) runs the
  full `schema` script before importing, which drops and recreates every table,
  `Voters` and `Votes` included. **It can't be used for repeated pushes.**
- The snapshot export (`website/inc/export-schema.inc`) covers only `Classes`,
  `Ranks`, `RegistrationInfo`, `Rounds`, `AwardTypes`, `Awards`, `Roster`,
  `RaceChart` and `RaceInfo`. It **omits** `Partitions`, `ConstituentClasses`
  and `BallotAwards`, which parent pages and voting need.
- Voting: `Voters(voterid, ballotid, identifier, when_cast, ip_addr)` and
  `Votes(voteid, awardid, racerid, voterid)`. The voter identifier is normally
  the session ID. Voting is opened and closed by the `balloting` RaceInfo key
  (`action.ballot.open.inc`), and can be protected by `ballot_password`. The
  awards on the ballot are in `BallotAwards`.
- Photos are files in the `photo-directory` and `car-photo-directory` (RaceInfo
  keys), referenced from `RegistrationInfo.imagefile` / `carphoto`.
- Parent pages (e.g. `racer-results.php`) poll the server on an interval
  (`setInterval`), so the mirror only has to keep its database current. Pages
  update themselves.
- A race has at most a few hundred racers and a few thousand result rows, so
  re-sending a whole table is cheap.

## Approaches considered

- **A. The cluster forwards parents to the venue** through an outbound tunnel, with
  no copying at all. It's the simplest and is live by construction, but the
  parent site goes down whenever the venue internet does, and every phone uses
  the venue's upload bandwidth.
- **B. The venue pushes changes to a cluster copy (chosen).** The mirror site stays
  up showing the last-known state and keeps collecting votes if the venue goes
  offline. The cost is building the sync: a mirror import that never touches
  votes, plus pulling votes back.
- **C. MySQL replication**, venue primary and mirror replica. It's live, but it
  depends on the unverified MySQL branch, and votes can't be written to a
  read-only replica, so it needs B's vote path anyway. Rejected.

The user chose **B**.

## Design

### Roles

| | Venue (authority) | Mirror (K3s) |
|---|---|---|
| Database | Source of truth for everything except votes | Copy of the parent-facing tables. Source of truth for votes |
| Who uses it | Timer, replay camera, coordinator, check-in, room kiosks, judges | Parents' phones |
| Writes allowed | Everything | `vote.cast` only (plus the mirror endpoint) |

### Data flow

```
 Venue                                          K3s (Slate Hill)
 ┌──────────────┐   push changed tables (~2s)  ┌──────────────┐
 │ DerbyNet     │ ───────────────────────────▶ │ DerbyNet     │ ◀── parents'
 │ (authority)  │   push new/changed photos    │ mirror       │     phones
 │              │ ◀─────────────────────────── │ (read+vote)  │
 └──────▲───────┘   pull Voters/Votes (~2s)    └──────────────┘
        │
   mirror agent (runs at the venue, outbound HTTPS only)
```

1. **Mirror agent (venue).** A small long-running process at the venue. Every
   ~2 seconds it:
   - Computes a cheap signature (row count, max id, content hash) for each
     mirrored table, then sends the **complete contents of each table whose
     signature changed** to the mirror endpoint.
   - Sends any photo file that is new or changed (tracked by path and
     size/mtime).
   - Fetches all `Voters`/`Votes` from the mirror and writes them into the
     venue database.
   Only the venue makes connections, all outbound HTTPS.
2. **Mirror endpoint (mirror).** A new action, e.g. `action.mirror.put`, that
   accepts one or more complete tables and **replaces just those tables' rows
   inside a single transaction**. It never runs the schema script and never
   touches `Voters` or `Votes`. Parents' pages never see a half-written table.
3. **Vote export (mirror).** A new query, e.g. `query.mirror.votes`, that returns
   all `Voters` and `Votes`.
4. **Vote import (venue).** The agent **adds or updates** votes in the venue
   database, matching each voter on `Voters.identifier`. It never deletes votes
   because they're missing from the mirror. If K3s moves or redeploys the
   mirror and it comes back empty or out of date, the venue keeps every vote it
   already has. Voting happens only on the mirror, so nothing at the venue
   conflicts with it. The venue's own vote page is disabled or redirects to the
   mirror URL.
5. **Vote resets (venue → mirror).** Deletions start at the venue and are pushed
   down to the mirror:
   - When judges take an award off the ballot, the mirror endpoint deletes the
     mirror's votes for any award that's no longer in the pushed
     `BallotAwards`.
   - An explicit **"clear all votes"** command from the venue (for example after
     a rehearsal) clears votes on both sides, in this order: mirror first, then
     the venue.
   - As a backstop, the venue counts only votes for awards currently in
     `BallotAwards`.

### Tables mirrored up

`Classes`, `Ranks`, `Partitions`, `ConstituentClasses`, `RegistrationInfo`,
`Rounds`, `Roster`, `RaceChart`, `AwardTypes`, `Awards` (with **`racerid`
always blanked** so winners never reach the mirror), `BallotAwards`, and a
**selected allowlist of `RaceInfo` keys**: what parent pages need (current
round/heat, scoring and display settings, `balloting`, `ballot_password`), not
venue-only settings such as photo directories or timer configuration.

### Locking down the mirror

- The mirror runs in a "mirror mode" setting. In mirror mode, every write
  action except `vote.cast`, the ballot password check, and the mirror endpoint
  is refused, and coordinator/admin pages are unavailable.
- The mirror endpoint and vote export require a shared secret (a token in a
  header) configured on both sides. They're never open to the public.

### Offline and recovery

- If the push or pull fails, the agent keeps retrying with a capped backoff.
  Racing at the venue never waits on it.
- After a gap, the first successful round sends every table whose signature
  differs from what the mirror last acknowledged, so the mirror catches up in
  one round.
- While the venue is offline, the mirror keeps serving the last-known state and
  keeps accepting votes. They reach the venue on the next successful pull.
- Voting open/closed is controlled at the venue and reaches the mirror through
  the `balloting` RaceInfo key. Votes cast in the seconds after closing but
  before the change syncs are accepted. That's an acceptable edge.

## Databases

- **Mirror: SQLite (decided 2026-11-29)** on the mirror's data volume, the same
  way the hosted DerbyNet has always run. The Jan 2026 race (2026/Pack166) ran
  on SQLite on the network share. That was checked on the volume on
  2026-11-29, and no MySQL was ever used. The user doesn't remember a concrete
  SQLite failure. **Keep SQLite until a real problem appears.**
- If one does (for example, locking errors on the NFS volume under the push
  plus parent load), the fallbacks are: move the mirror's volume to local
  storage on one node, or switch to MySQL using `feature/mysql-schema`, which
  then needs its full end-to-end test.
- The mirror endpoint's table replace runs in one SQLite transaction, so
  parents never see a half-written table.
- **Venue: SQLite** on the venue PC's local disk.
- The agent works in terms of table rows (like the snapshot format), not
  database files, so the two sides stay independent of each other's storage.

## Depends on

- **Mirror image built from the fork.** The mirror endpoint and vote export are
  fork code, so K3s runs an image built from the fork's
  `installer/docker/Dockerfile`, not upstream's `derbynet_server:v11.0`.

- **A separate fix: permission checks on `query.ballot.results` and
  `query.award.list`.** Today neither checks permissions, so anyone who can
  reach a DerbyNet server can read live vote counts with racer names, and award
  winners once they're assigned. That's true of any internet-facing DerbyNet,
  last year's hosted setup included, not just this mirror. It's being handled
  as its own change, and it's a good candidate for upstream. Until it lands, the
  mirror would expose live vote counts (winners are covered by the blanking
  above). It should land before the mirror is used at a race.
- Because those queries will need judge or coordinator permission, and mirror
  mode refuses admin logins, the mirror shows no vote counts at all. Votes are
  tallied at the venue.

## Calls made by Claude (not discussed with the user)

- Winners never reach the mirror: the agent blanks `Awards.racerid` before
  pushing. DerbyNet doesn't record which awards have been presented (only the
  one currently on screen, `current_award_key`), so "release after
  presentation" has nothing to check against.

- The mirror endpoint replaces whole tables rather than tracking row-level
  changes. Tables are small, and this avoids adding change tracking to DerbyNet.
- The mirror agent runs as a separate process at the venue rather than inside
  DerbyNet's request handling, so a sync problem can't slow down racing.
- Voting happens only on the mirror. Votes come down **add/update only**, keyed
  on the voter identifier, so a mirror that comes back empty can't wipe the
  venue's votes. Deletions only flow from the venue to the mirror.
- The mirror's DerbyNet runs as **exactly one replica**, because voters are
  identified by their PHP session and the database is a single SQLite file.
- **PHP sessions on the mirror must survive the pod moving** (for example, a
  session directory on the mirror's persistent volume). Otherwise a reschedule
  mid-event lets parents vote again under a new session. The method is left to
  the builder.

## Left to the builder

- The agent's language and packaging (PHP CLI fits the codebase; Python fits
  the headless-camera tooling) and how it runs (systemd service, like
  `derbynet-camera.service`).
- The exact table signature method and the wire format for the mirror endpoint.
- The exact `RaceInfo` allowlist, built by checking what parent pages read.
- How mirror mode is configured and enforced in `action.php`.
- How photos are transferred (reusing the snapshot's hex encoding or a separate
  upload).
