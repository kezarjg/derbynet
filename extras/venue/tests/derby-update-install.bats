#!/usr/bin/env bats

load helpers

setup() {
  setup_common
  source "$BATS_TEST_DIRNAME/../derby-update"
  stub_dpkg_and_apt
  unset POLL_BODY HEALTH_FAIL SETUP_REDIRECT
  DERBY_FORCE=0
}

installed() { echo -n "$1" > "$BATS_TEST_TMPDIR/installed"; }

@test "cmd_update does nothing when already at the latest version" {
  installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1866+kezar.ab12cd3
  stub_curl_venue
  run cmd_update latest
  [ "$status" -eq 0 ]
  [[ "$output" == *"already at 11.0-1866+kezar.ab12cd3"* ]]
  [ ! -f "$BATS_TEST_TMPDIR/apt.log" ]
}

@test "cmd_update backs up, caches and installs a newer version" {
  installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  printf '#!/bin/bash\necho new-derby-update\n' > "$FIXTURES/derby-update"
  stub_curl_venue
  run cmd_update latest
  [ "$status" -eq 0 ]
  grep -qx "install -y --allow-downgrades $DERBY_CACHE_DIR/derbynet-server_11.0-1867+kezar.cd34ef5_all.deb" "$BATS_TEST_TMPDIR/apt.log"
  ls "$DERBY_BACKUP_DIR"/derbynet-*.tar.gz
  [ -x "$DERBY_SBIN/derby-update" ]
  grep -q new-derby-update "$DERBY_SBIN/derby-update"
}

@test "cmd_update touches nothing when the download fails" {
  installed 11.0-1866+kezar.ab12cd3
  stub_curl_venue
  run cmd_update latest
  [ "$status" -ne 0 ]
  [[ "$output" == *"download or checksum failed"* ]]
  [ ! -f "$BATS_TEST_TMPDIR/apt.log" ]
  [ -z "$(ls -A "$DERBY_BACKUP_DIR" 2>/dev/null)" ]
}

@test "cmd_update reports a failed health check and points to --rollback" {
  installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  stub_curl_venue
  export HEALTH_FAIL=1
  run cmd_update latest
  [ "$status" -eq 4 ]
  [[ "$output" == *"--rollback"* ]]
}

@test "health_check accepts any JSON object, such as a not-set-up failure" {
  export POLL_BODY='{"outcome":{"summary":"failure","code":"nodatabase"}}'
  stub_curl_venue
  run health_check
  [ "$status" -eq 0 ]
}

@test "health_check accepts a fresh server that redirects to setup.php" {
  export SETUP_REDIRECT=1
  stub_curl_venue
  run health_check
  [ "$status" -eq 0 ]
}

@test "cmd_update refuses mid-heat unless forced" {
  installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  export POLL_BODY='{"timer-state":{"state":4}}'
  stub_curl_venue
  run cmd_update latest
  [ "$status" -eq 3 ]
  [ ! -f "$BATS_TEST_TMPDIR/apt.log" ]
  DERBY_FORCE=1
  run cmd_update latest
  [ "$status" -eq 0 ]
  [ -f "$BATS_TEST_TMPDIR/apt.log" ]
}

@test "cmd_rollback installs the newest cached version below the installed one" {
  installed 11.0-1867+kezar.cd34ef5
  mkdir -p "$DERBY_CACHE_DIR"
  for v in 11.0-1865+kezar.774bf40 11.0-1866+kezar.ab12cd3 11.0-1867+kezar.cd34ef5; do
    make_deb "$v" "$DERBY_CACHE_DIR/derbynet-server_${v}_all.deb"
  done
  stub_curl_venue
  run cmd_rollback
  [ "$status" -eq 0 ]
  grep -qx "install -y --allow-downgrades $DERBY_CACHE_DIR/derbynet-server_11.0-1866+kezar.ab12cd3_all.deb" "$BATS_TEST_TMPDIR/apt.log"
}

@test "cmd_rollback reports when no earlier version is cached" {
  installed 11.0-1867+kezar.cd34ef5
  mkdir -p "$DERBY_CACHE_DIR"
  make_deb 11.0-1867+kezar.cd34ef5 "$DERBY_CACHE_DIR/derbynet-server_11.0-1867+kezar.cd34ef5_all.deb"
  run cmd_rollback
  [ "$status" -eq 5 ]
  [[ "$output" == *"no earlier version cached"* ]]
  [ ! -f "$BATS_TEST_TMPDIR/apt.log" ]
}

@test "cmd_update stops without installing when the backup fails" {
  installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  mkdir -p "$BATS_TEST_TMPDIR/data/lib/race"
  sqlite3 "$BATS_TEST_TMPDIR/data/lib/race/derbynet.sqlite3" "create table t(i int);"
  stub_curl_venue
  stub sqlite3 'exit 1'
  run cmd_update latest
  [ "$status" -eq 6 ]
  [[ "$output" == *"backup failed"* ]]
  [ ! -f "$BATS_TEST_TMPDIR/apt.log" ]
}
