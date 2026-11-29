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

# DerbyNet's own prerm deletes local/config-database.inc and config-roles.inc
# on every upgrade; simulate that in the apt-get stub.
stub_apt_with_prerm_bug() {
  stub apt-get 'echo "$*" >> "$BATS_TEST_TMPDIR/apt.log"; rm -f "$DERBY_CONFIG_DIR"/config-database.inc "$DERBY_CONFIG_DIR"/config-roles.inc'
}

@test "cmd_update keeps DerbyNet's setup files across the install" {
  installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  echo "db-config" > "$DERBY_CONFIG_DIR/config-database.inc"
  echo "roles-config" > "$DERBY_CONFIG_DIR/config-roles.inc"
  stub_curl_venue
  stub_apt_with_prerm_bug
  run cmd_update latest
  [ "$status" -eq 0 ]
  [ "$(cat "$DERBY_CONFIG_DIR/config-database.inc")" = "db-config" ]
  [ "$(cat "$DERBY_CONFIG_DIR/config-roles.inc")" = "roles-config" ]
}

@test "cmd_rollback keeps DerbyNet's setup files across the install" {
  installed 11.0-1867+kezar.cd34ef5
  mkdir -p "$DERBY_CACHE_DIR"
  make_deb 11.0-1866+kezar.ab12cd3 "$DERBY_CACHE_DIR/derbynet-server_11.0-1866+kezar.ab12cd3_all.deb"
  echo "db-config" > "$DERBY_CONFIG_DIR/config-database.inc"
  echo "roles-config" > "$DERBY_CONFIG_DIR/config-roles.inc"
  stub_curl_venue
  stub_apt_with_prerm_bug
  run cmd_rollback
  [ "$status" -eq 0 ]
  [ "$(cat "$DERBY_CONFIG_DIR/config-database.inc")" = "db-config" ]
  [ "$(cat "$DERBY_CONFIG_DIR/config-roles.inc")" = "roles-config" ]
}

@test "cmd_update on a fresh, not-yet-set-up server creates no setup files" {
  installed 11.0-1866+kezar.ab12cd3
  publish_fixture 11.0-1867+kezar.cd34ef5
  stub_curl_venue
  stub_apt_with_prerm_bug
  run cmd_update latest
  [ "$status" -eq 0 ]
  [ ! -e "$DERBY_CONFIG_DIR/config-database.inc" ]
  [ ! -e "$DERBY_CONFIG_DIR/config-roles.inc" ]
}

@test "self_update installs a changed derby-mirror and try-restarts the service" {
  printf '#!/bin/bash\necho new-derby-update\n' > "$FIXTURES/derby-update"
  printf '#!/usr/bin/env php\n<?php // new mirror\n' > "$FIXTURES/derby-mirror"
  stub_curl_fixtures
  stub systemctl 'echo "$*" >> "$BATS_TEST_TMPDIR/systemctl.log"'
  run self_update latest
  [ "$status" -eq 0 ]
  [ -x "$DERBY_SBIN/derby-mirror" ]
  grep -q 'new mirror' "$DERBY_SBIN/derby-mirror"
  grep -qx 'try-restart derby-mirror' "$BATS_TEST_TMPDIR/systemctl.log"
}

@test "self_update leaves an unchanged derby-mirror alone, without restarting" {
  printf '#!/bin/bash\necho new-derby-update\n' > "$FIXTURES/derby-update"
  printf 'same mirror\n' > "$FIXTURES/derby-mirror"
  mkdir -p "$DERBY_SBIN"
  cp "$FIXTURES/derby-mirror" "$DERBY_SBIN/derby-mirror"
  stub_curl_fixtures
  stub systemctl 'echo "$*" >> "$BATS_TEST_TMPDIR/systemctl.log"'
  run self_update latest
  [ "$status" -eq 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/systemctl.log" ]
}

@test "self_update warns but succeeds when derby-mirror cannot be downloaded" {
  printf '#!/bin/bash\necho new-derby-update\n' > "$FIXTURES/derby-update"
  stub_curl_fixtures
  stub systemctl 'echo "$*" >> "$BATS_TEST_TMPDIR/systemctl.log"'
  run self_update latest
  [ "$status" -eq 0 ]
  [[ "$output" == *"derby-mirror"* ]]
  [ ! -f "$BATS_TEST_TMPDIR/systemctl.log" ]
  [ ! -e "$DERBY_SBIN/derby-mirror" ]
}
