#!/usr/bin/env bats
# derbynet-replay-ctl, with systemctl, php and ffmpeg stubbed.

load helpers

CTL="$BATS_TEST_DIRNAME/../../replay-recorder/derbynet-replay-ctl"

setup() {
  setup_common
  export DERBYNET_REPLAY_LIB="$BATS_TEST_DIRNAME/../../replay-recorder"
  export DERBYNET_REPLAY_CONF="$BATS_TEST_TMPDIR/derbynet-replay.conf"
  export CALLS="$BATS_TEST_TMPDIR/calls.log"
  : > "$CALLS"
  export DERBYNET_REPLAY_SETTLE=0
  SHM="$BATS_TEST_TMPDIR/shm"
  mkdir -p "$SHM/segments"
  stub systemctl 'echo "systemctl $*" >> "$CALLS"
case "$1" in is-active) echo active;; is-enabled) echo enabled;; esac
exit 0'
  stub php 'echo "php $* [web=$DERBYNET_WEBSITE_DIR conf=$DERBYNET_CONFIG_DIR]" >> "$CALLS"'
}

good_conf() {
  cat > "$DERBYNET_REPLAY_CONF" <<CONF
server_url = http://venue.example/derbynet/
timer_password = s3cret"x
shm_dir = $SHM
CONF
}

@test "enable refuses and says how to create the conf when it is missing" {
  run "$CTL" enable
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not exist"* ]]
  [[ "$output" == *"derbynet-replay.conf.sample"* ]]
  [ ! -s "$CALLS" ]
}

@test "enable refuses while the placeholder password is still there" {
  sed 's/^timer_password.*/timer_password = CHANGE-ME/' \
    "$BATS_TEST_DIRNAME/../../replay-recorder/derbynet-replay.conf.sample" > "$DERBYNET_REPLAY_CONF"
  run "$CTL" enable
  [ "$status" -ne 0 ]
  [[ "$output" == *"placeholder"* ]]
  [ ! -s "$CALLS" ]
}

@test "the shipped sample is refused as it is" {
  cp "$BATS_TEST_DIRNAME/../../replay-recorder/derbynet-replay.conf.sample" "$DERBYNET_REPLAY_CONF"
  run "$CTL" enable
  [ "$status" -ne 0 ]
  [[ "$output" == *"placeholder"* ]]
}

@test "enable writes the RaceInfo keys and starts both units" {
  good_conf
  run "$CTL" enable
  [ "$status" -eq 0 ]
  grep -q "raceinfo.php set _websocket_url /derbynet/ws " "$CALLS"
  grep -q "raceinfo.php set _ws_trigger_port 8020:127.0.0.1 " "$CALLS"
  grep -q "raceinfo.php set replay-clip-mode 1 " "$CALLS"
  grep -q "\[web=/var/www/html/derbynet conf=\]" "$CALLS"
  grep -qx "systemctl enable --now derbynet-replay-ws.service" "$CALLS"
  grep -qx "systemctl enable --now derbynet-replay.service" "$CALLS"
}

@test "disable stops the units and clears the three keys, even without a conf" {
  run "$CTL" disable
  [ "$status" -eq 0 ]
  grep -qx "systemctl disable --now derbynet-replay-ws.service" "$CALLS"
  grep -qx "systemctl disable --now derbynet-replay.service" "$CALLS"
  for k in _websocket_url _ws_trigger_port replay-clip-mode; do
    grep -q "raceinfo.php delete $k " "$CALLS"
  done
}

@test "--disable is accepted (the prerm uses either form)" {
  run "$CTL" --disable
  [ "$status" -eq 0 ]
}

@test "disable reports a RaceInfo key it could not clear" {
  stub php 'exit 2'
  run "$CTL" disable
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not clear"* ]]
}

@test "still takes a frame from the newest complete segment while the recorder runs" {
  good_conf
  touch "$SHM/segments/seg000001.ts" "$SHM/segments/seg000002.ts" "$SHM/segments/seg000003.ts"
  stub ffmpeg 'echo "ffmpeg $*" >> "$CALLS"; for a; do out="$a"; done; echo jpeg > "$out"'
  run "$CTL" still "$BATS_TEST_TMPDIR/out.jpg"
  [ "$status" -eq 0 ]
  grep -q "ffmpeg .*-i $SHM/segments/seg000002.ts .*$BATS_TEST_TMPDIR/out.jpg" "$CALLS"
  [ -s "$BATS_TEST_TMPDIR/out.jpg" ]
}

@test "still falls back to the preview image, then fails when there is nothing" {
  good_conf
  echo preview > "$SHM/preview.jpg"
  run "$CTL" still "$BATS_TEST_TMPDIR/out.jpg"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/out.jpg")" = preview ]
  rm "$SHM/preview.jpg"
  run "$CTL" still "$BATS_TEST_TMPDIR/out2.jpg"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no camera frames"* ]]
}

@test "still needs a file name" {
  run "$CTL" still
  [ "$status" -ne 0 ]
  [[ "$output" == *"usage"* ]]
}

@test "test sends DerbyNet's test replay through raceinfo.php, with no login" {
  good_conf
  run "$CTL" test
  [ "$status" -eq 0 ]
  [[ "$output" == *"test replay sent"* ]]
  grep -q "raceinfo.php test \[web=/var/www/html/derbynet conf=\]" "$CALLS"
  ! grep -q "role.login" "$CALLS"
}

@test "test works with the defaults when there is no conf" {
  run "$CTL" test
  [ "$status" -eq 0 ]
  grep -q "raceinfo.php test " "$CALLS"
}

@test "test reports DerbyNet only queueing the test replay" {
  good_conf
  stub php 'echo "raceinfo.php: DerbyNet queued the test replay for polling replay pages instead of sending it over the WebSocket, so the recorder did not get it (is derbynet-replay-ws running, and _ws_trigger_port set?)" >&2; exit 4'
  run "$CTL" test
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not send the test replay: DerbyNet queued"* ]]
  [[ "$output" != *"test replay sent"* ]]
}

@test "test reports DerbyNet dropping the test replay" {
  good_conf
  stub php 'echo "raceinfo.php: DerbyNet did not send the test replay (no replay connected: is the recorder running?)" >&2; exit 3'
  run "$CTL" test
  [ "$status" -ne 0 ]
  [[ "$output" == *"no replay connected"* ]]
  [[ "$output" != *"test replay sent"* ]]
}

@test "status shows both units and the recorder's last report" {
  good_conf
  echo '{"state":"ok","fps":119.9}' > "$SHM/status.json"
  run "$CTL" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"derbynet-replay-ws.service"* ]]
  [[ "$output" == *"active (enabled)"* ]]
  [[ "$output" == *'"fps": 119.9'* ]]
}

@test "status mentions a missing conf and fails when the recorder has no report" {
  run "$CTL" status
  [ "$status" -ne 0 ]
  [[ "$output" == *"missing"* ]]
}

@test "an unknown command prints usage" {
  run "$CTL" frobnicate
  [ "$status" -eq 2 ]
  [[ "$output" == *"Usage:"* ]]
}

@test "enable starts the units before it writes any RaceInfo key" {
  good_conf
  run "$CTL" enable
  [ "$status" -eq 0 ]
  [ "$(grep -n 'systemctl enable --now derbynet-replay.service' "$CALLS" | cut -d: -f1)" -lt \
    "$(grep -n 'raceinfo.php set' "$CALLS" | head -1 | cut -d: -f1)" ]
}

@test "enable writes no keys, clears them and fails when a unit won't start" {
  good_conf
  stub systemctl 'echo "systemctl $*" >> "$CALLS"
case "$1" in is-active) [ "$2" = --quiet ] && [ "$3" = derbynet-replay.service ] && exit 3; echo active;; esac
exit 0'
  run "$CTL" enable
  [ "$status" -ne 0 ]
  [[ "$output" == *"not running: derbynet-replay.service"* ]]
  ! grep -q 'raceinfo.php set' "$CALLS"
  for k in _websocket_url _ws_trigger_port replay-clip-mode; do
    grep -q "raceinfo.php delete $k " "$CALLS"
  done
}

@test "enable clears the keys again when writing them fails part-way" {
  good_conf
  stub php 'echo "php $*" >> "$CALLS"; [ "$2" = "set" ] && [ "$3" = replay-clip-mode ] && exit 2; exit 0'
  run "$CTL" enable
  [ "$status" -ne 0 ]
  grep -q "raceinfo.php delete replay-clip-mode" "$CALLS"
}
