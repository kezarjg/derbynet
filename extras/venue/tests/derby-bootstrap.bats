#!/usr/bin/env bats

load helpers

setup() {
  setup_common
  export DERBY_ETC="$BATS_TEST_TMPDIR/etc"
  export DERBY_KEYRINGS="$BATS_TEST_TMPDIR/keyrings"
  export DERBY_SYSTEMD="$BATS_TEST_TMPDIR/systemd"
  source "$BATS_TEST_DIRNAME/../derby-bootstrap"
}

@test "write_apt_pin blocks derbynet-server from derbynet.org" {
  write_apt_pin
  run cat "$DERBY_ETC/apt/preferences.d/derbynet-server-fork"
  [ "$output" = "$(printf 'Package: derbynet-server\nPin: origin derbynet.org\nPin-Priority: -1')" ]
}

@test "write_apt_source writes the upstream source line and fetches the key" {
  echo "fake key" > "$FIXTURES/derbynet.gpg"
  stub_curl_fixtures
  write_apt_source
  run cat "$DERBY_ETC/apt/sources.list.d/derbynet.list"
  [ "$output" = "deb [arch=all signed-by=/usr/share/keyrings/derbynet-archive-keyring.gpg] https://derbynet.org/debian stable main" ]
  [ -s "$DERBY_KEYRINGS/derbynet-archive-keyring.gpg" ]
}

@test "write_apt_source fails when the key cannot be fetched" {
  stub curl 'exit 22'
  run write_apt_source
  [ "$status" -ne 0 ]
  [ ! -e "$DERBY_ETC/apt/sources.list.d/derbynet.list" ]
}

@test "write_timer_conf points the timer at the local server, headless, without a password" {
  write_timer_conf
  f="$DERBY_ETC/derbynet.conf"
  grep -qx 'DERBYNET_SERVER="http://localhost/derbynet"' "$f"
  grep -q -- '-u Timer' "$f"
  grep -q -- '-x' "$f"
  ! grep -qE '^[^#]*-p ' "$f"
}

@test "write_timer_conf leaves an existing config alone" {
  mkdir -p "$DERBY_ETC"
  echo 'DERBYNET_SERVER="http://example"' > "$DERBY_ETC/derbynet.conf"
  before="$(sha256sum < "$DERBY_ETC/derbynet.conf")"
  write_timer_conf
  [ "$(sha256sum < "$DERBY_ETC/derbynet.conf")" = "$before" ]
}

@test "write_timer_conf appends to the stock template shipped by derbynet-extras" {
  mkdir -p "$DERBY_ETC"
  cp "$BATS_TEST_DIRNAME/../../derbynet.conf" "$DERBY_ETC/derbynet.conf"
  write_timer_conf
  f="$DERBY_ETC/derbynet.conf"
  grep -qx 'DERBYNET_SERVER="http://localhost/derbynet"' "$f"
  grep -q -- '-x' "$f"
  # the stock comments are still there
  grep -q 'should NOT have a trailing slash' "$f"
  # and running it again adds nothing
  before="$(sha256sum < "$f")"
  write_timer_conf
  [ "$(sha256sum < "$f")" = "$before" ]
}

@test "write_timer_service runs the packaged launcher as derbytimer, restarting on failure" {
  export DERBY_SYSTEMD="$BATS_TEST_TMPDIR/systemd"
  write_timer_service
  f="$DERBY_SYSTEMD/derbynet-timer.service"
  grep -qx 'ExecStart=/usr/share/derbynet/scripts/derby-timer.sh' "$f"
  grep -qx 'User=derbytimer' "$f"
  grep -qx 'SupplementaryGroups=dialout' "$f"
  grep -qx 'Restart=always' "$f"
  grep -qx 'StateDirectory=derbynet-timer' "$f"
  grep -qx 'WorkingDirectory=/var/lib/derbynet-timer' "$f"
  grep -qx 'WantedBy=multi-user.target' "$f"
}

@test "write_mirror_service runs the agent as derbymirror in www-data, only once its config exists" {
  export DERBY_SYSTEMD="$BATS_TEST_TMPDIR/systemd"
  write_mirror_service
  f="$DERBY_SYSTEMD/derby-mirror.service"
  grep -qx 'ExecStart=/usr/local/sbin/derby-mirror' "$f"
  grep -qx 'ConditionPathExists=/etc/derby-mirror.conf' "$f"
  grep -qx 'Restart=always' "$f"
  grep -qx 'RestartSec=5' "$f"
  grep -qx 'After=network-online.target nginx.service' "$f"
  grep -qx 'User=derbymirror' "$f"
  grep -qx 'Group=www-data' "$f"
  grep -qx 'SupplementaryGroups=derbymirror' "$f"
  grep -qx 'StateDirectory=derby-mirror' "$f"
  grep -qx 'UMask=0002' "$f"
  ! grep -q 'User=root' "$f"
  grep -qx 'WantedBy=multi-user.target' "$f"
}

@test "ensure_mirror_user creates derbymirror with its own group, in www-data" {
  stub id 'exit 1'
  stub useradd 'echo "$*" >> "$BATS_TEST_TMPDIR/useradd.log"'
  ensure_mirror_user
  grep -q -- '--system' "$BATS_TEST_TMPDIR/useradd.log"
  grep -q -- '--user-group' "$BATS_TEST_TMPDIR/useradd.log"
  grep -q -- '--groups www-data' "$BATS_TEST_TMPDIR/useradd.log"
  grep -q -- '--shell /usr/sbin/nologin' "$BATS_TEST_TMPDIR/useradd.log"
  grep -q 'derbymirror$' "$BATS_TEST_TMPDIR/useradd.log"
}

@test "ensure_mirror_user adds an existing user missing from www-data" {
  stub id 'echo derbymirror'
  stub useradd 'echo called >> "$BATS_TEST_TMPDIR/useradd.log"'
  stub usermod 'echo "$*" >> "$BATS_TEST_TMPDIR/usermod.log"'
  ensure_mirror_user
  [ ! -e "$BATS_TEST_TMPDIR/useradd.log" ]
  grep -qx -- '-aG www-data derbymirror' "$BATS_TEST_TMPDIR/usermod.log"
}

@test "ensure_mirror_user leaves an existing user in www-data alone" {
  stub id 'echo derbymirror www-data'
  stub usermod 'echo called >> "$BATS_TEST_TMPDIR/usermod.log"'
  stub useradd 'echo called >> "$BATS_TEST_TMPDIR/useradd.log"'
  ensure_mirror_user
  [ ! -e "$BATS_TEST_TMPDIR/useradd.log" ]
  [ ! -e "$BATS_TEST_TMPDIR/usermod.log" ]
}

@test "fix_mirror_config_perms makes an existing config 0640 root:derbymirror" {
  mkdir -p "$DERBY_ETC"
  echo 'token = "x"' > "$DERBY_ETC/derby-mirror.conf"
  chmod 0600 "$DERBY_ETC/derby-mirror.conf"
  stub chown 'echo "$*" >> "$BATS_TEST_TMPDIR/chown.log"'
  fix_mirror_config_perms
  [ "$(stat -c %a "$DERBY_ETC/derby-mirror.conf")" = 640 ]
  grep -qx "root:derbymirror $DERBY_ETC/derby-mirror.conf" "$BATS_TEST_TMPDIR/chown.log"
}

@test "fix_mirror_config_perms does nothing without a config" {
  stub chown 'echo called >> "$BATS_TEST_TMPDIR/chown.log"'
  fix_mirror_config_perms
  [ ! -e "$BATS_TEST_TMPDIR/chown.log" ]
  [ ! -e "$DERBY_ETC/derby-mirror.conf" ]
}
