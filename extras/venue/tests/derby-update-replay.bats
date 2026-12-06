#!/usr/bin/env bats

load helpers

setup() {
  setup_common
  source "$BATS_TEST_DIRNAME/../derby-update"
  stub_dpkg_and_apt
  unset POLL_BODY HEALTH_FAIL SETUP_REDIRECT
  DERBY_FORCE=0
  DERBY_WITH_REPLAY=0
}

installed() { echo -n "$1" > "$BATS_TEST_TMPDIR/installed"; }
replay_installed() { echo -n "$1" > "$BATS_TEST_TMPDIR/replay-installed"; }

@test "cmd_update installs the replay package when it is already installed" {
  installed 11.0-1866+kezar.ab12cd3
  replay_installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  publish_replay_fixture 11.0-1867+kezar.cd34ef5
  stub_curl_venue
  run cmd_update latest
  [ "$status" -eq 0 ]
  grep -qx "install -y --allow-downgrades $DERBY_CACHE_DIR/derbynet-server_11.0-1867+kezar.cd34ef5_all.deb" "$BATS_TEST_TMPDIR/apt.log"
  grep -qx "install -y --allow-downgrades $DERBY_CACHE_DIR/derbynet-replay_11.0-1867+kezar.cd34ef5_all.deb" "$BATS_TEST_TMPDIR/apt.log"
  # server first: the replay package depends on it
  [ "$(grep -n derbynet-server_ "$BATS_TEST_TMPDIR/apt.log" | cut -d: -f1)" -lt "$(grep -n derbynet-replay_ "$BATS_TEST_TMPDIR/apt.log" | cut -d: -f1)" ]
  [[ "$output" == *"installed replay 11.0-1867+kezar.cd34ef5 (was 11.0-1866+kezar.ab12cd3)"* ]]
}

@test "cmd_update skips the replay package when it is not installed and --with-replay is absent" {
  installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  publish_replay_fixture 11.0-1867+kezar.cd34ef5
  stub_curl_venue
  run cmd_update latest
  [ "$status" -eq 0 ]
  ! grep -q derbynet-replay "$BATS_TEST_TMPDIR/apt.log"
}

@test "--with-replay installs the replay package for the first time" {
  installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  publish_replay_fixture 11.0-1867+kezar.cd34ef5
  stub_curl_venue
  DERBY_WITH_REPLAY=1
  run cmd_update latest
  [ "$status" -eq 0 ]
  grep -q "derbynet-replay_11.0-1867+kezar.cd34ef5_all.deb" "$BATS_TEST_TMPDIR/apt.log"
  [[ "$output" == *"installed replay 11.0-1867+kezar.cd34ef5 (was none)"* ]]
}

@test "the replay package is refreshed even when the server is already current" {
  installed 11.0-1867+kezar.cd34ef5
  replay_installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  publish_replay_fixture 11.0-1867+kezar.cd34ef5
  stub_curl_venue
  run cmd_update latest
  [ "$status" -eq 0 ]
  [[ "$output" == *"already at 11.0-1867+kezar.cd34ef5"* ]]
  ! grep -q derbynet-server_ "$BATS_TEST_TMPDIR/apt.log"
  grep -q "derbynet-replay_11.0-1867+kezar.cd34ef5_all.deb" "$BATS_TEST_TMPDIR/apt.log"
}

@test "a replay package that is already current is left alone" {
  installed 11.0-1867+kezar.cd34ef5
  replay_installed 11.0-1867+kezar.cd34ef5
  publish_fixture 11.0-1867+kezar.cd34ef5
  publish_replay_fixture 11.0-1867+kezar.cd34ef5
  stub_curl_venue
  run cmd_update latest
  [ "$status" -eq 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/apt.log" ]
}

@test "a missing replay asset does not undo the server update but is reported" {
  installed 11.0-1866+kezar.ab12cd3
  replay_installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  stub_curl_venue
  run cmd_update latest
  [ "$status" -eq 8 ]
  [[ "$output" == *"installed 11.0-1867+kezar.cd34ef5"* ]]
  [[ "$output" == *"replay"* ]]
  grep -q derbynet-server_ "$BATS_TEST_TMPDIR/apt.log"
}

@test "main accepts --with-replay" {
  installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  publish_replay_fixture 11.0-1867+kezar.cd34ef5
  stub_curl_venue
  run main --with-replay
  [ "$status" -eq 0 ]
  grep -q derbynet-replay_ "$BATS_TEST_TMPDIR/apt.log"
}

@test "cmd_status shows the replay version when installed" {
  installed 11.0-1866+kezar.ab12cd3
  replay_installed 11.0-1866+kezar.ab12cd3
  stub_curl_venue
  run cmd_status
  [[ "$output" == *"replay: 11.0-1866+kezar.ab12cd3"* ]]
}

@test "a replay package left unconfigured (iF) is retried even at the current version" {
  installed 11.0-1867+kezar.cd34ef5
  replay_installed 11.0-1867+kezar.cd34ef5
  printf 'iF ' > "$BATS_TEST_TMPDIR/replay-abbrev"
  publish_fixture 11.0-1867+kezar.cd34ef5
  publish_replay_fixture 11.0-1867+kezar.cd34ef5
  stub_curl_venue
  run cmd_update latest
  [ "$status" -eq 0 ]
  grep -q "derbynet-replay_11.0-1867+kezar.cd34ef5_all.deb" "$BATS_TEST_TMPDIR/apt.log"
}

@test "every installed-but-unconfigured state counts as installed; removed does not" {
  replay_installed 1.0
  for ab in "iF " "iU " "iH " "iW " "it " "hU "; do
    printf '%s' "$ab" > "$BATS_TEST_TMPDIR/replay-abbrev"
    [ "$(replay_installed_version)" = 1.0 ]
    [ "$(replay_state)" = "needs repair" ]
  done
  printf 'rc ' > "$BATS_TEST_TMPDIR/replay-abbrev"
  [ -z "$(replay_installed_version)" ]
  [ -z "$(replay_state)" ]
}

@test "cmd_status reports a replay package that needs repair" {
  installed 11.0-1866+kezar.ab12cd3
  replay_installed 11.0-1866+kezar.ab12cd3
  printf 'iF ' > "$BATS_TEST_TMPDIR/replay-abbrev"
  stub_curl_venue
  run cmd_status
  [[ "$output" == *"replay: 11.0-1866+kezar.ab12cd3"* ]]
  [[ "$output" == *"not configured"* ]]
}
