#!/usr/bin/env bats
# Maintainer scripts of the derbynet-replay package, run against a fake root.

load helpers

POSTINST="$BATS_TEST_DIRNAME/../../../installer/debian/replay/postinst"
PRERM="$BATS_TEST_DIRNAME/../../../installer/debian/replay/prerm"

setup() {
  setup_common
  export DERBYNET_REPLAY_ROOT="$BATS_TEST_TMPDIR/root"
  SITE="$DERBYNET_REPLAY_ROOT/etc/nginx/sites-available/default"
  mkdir -p "$DERBYNET_REPLAY_ROOT/etc/nginx/sites-available" \
           "$DERBYNET_REPLAY_ROOT/etc/nginx/derbynet" \
           "$DERBYNET_REPLAY_ROOT/usr/bin" "$DERBYNET_REPLAY_ROOT/usr/share/derbynet-replay"
  cat > "$SITE" <<'SITE'
server {
	listen 80 default_server;
	include derbynet/location.snippet;
	location / {
		try_files $uri $uri/ =404;
	}
}
SITE
  stub getent 'exit 0'
  stub adduser 'echo "adduser $*" >> "$BATS_TEST_TMPDIR/calls.log"'
  stub chown 'echo "chown $*" >> "$BATS_TEST_TMPDIR/calls.log"'
  stub systemctl 'echo "systemctl $*" >> "$BATS_TEST_TMPDIR/calls.log"'
  stub nginx 'echo "nginx $*" >> "$BATS_TEST_TMPDIR/calls.log"
[ "$1" = "-t" ] && [ -n "${NGINX_FAIL:-}" ] && { echo "nginx: [emerg] bad" >&2; exit 1; }
exit 0'
  unset NGINX_FAIL
}

includes() { grep -c 'derbynet/replay-websocket.snippet' "$SITE" || true; }

@test "postinst adds one include before location / and is idempotent" {
  run sh "$POSTINST" configure
  [ "$status" -eq 0 ]
  run sh "$POSTINST" configure
  [ "$status" -eq 0 ]
  [ "$(includes)" = 1 ]
  # order: location.snippet, then ours, then location /
  grep -n 'derbynet/' "$SITE" | cut -d: -f1 | tr '\n' ' ' | grep -qx '3 4 '
  [ "$(sed -n 5p "$SITE" | tr -d '\t')" = "location / {" ]
  # the existing line is untouched
  [ "$(grep -c 'include derbynet/location.snippet;' "$SITE")" = 1 ]
}

@test "postinst reloads nginx after a passing nginx -t" {
  run sh "$POSTINST" configure
  [ "$status" -eq 0 ]
  grep -qx "nginx -t" "$BATS_TEST_TMPDIR/calls.log"
  grep -qx "nginx -s reload" "$BATS_TEST_TMPDIR/calls.log"
}

@test "postinst takes the include out again and fails when nginx -t fails" {
  export NGINX_FAIL=1
  cp "$SITE" "$BATS_TEST_TMPDIR/site.before"
  run sh "$POSTINST" configure
  [ "$status" -ne 0 ]
  [[ "$output" == *"nginx -t failed"* ]]
  [ "$(includes)" = 0 ]
  cmp "$SITE" "$BATS_TEST_TMPDIR/site.before"
  ! grep -qx "nginx -s reload" "$BATS_TEST_TMPDIR/calls.log"
}

@test "postinst fails clearly when the site has no location / line" {
  printf 'server {\n}\n' > "$SITE"
  run sh "$POSTINST" configure
  [ "$status" -ne 0 ]
  [[ "$output" == *"location /"* ]]
}

@test "postinst creates the user, state directory and command link, but not the conf" {
  run sh "$POSTINST" configure
  [ "$status" -eq 0 ]
  [ -d "$DERBYNET_REPLAY_ROOT/var/lib/derbynet-replay" ]
  [ -L "$DERBYNET_REPLAY_ROOT/usr/bin/derbynet-replay" ]
  [ ! -e "$DERBYNET_REPLAY_ROOT/etc/derbynet-replay.conf" ]
}

@test "postinst creates the system user when missing, in video, render and www-data" {
  stub getent '[ "$1" = group ] && exit 0; exit 2'
  run sh "$POSTINST" configure
  [ "$status" -eq 0 ]
  grep -q "^adduser --system" "$BATS_TEST_TMPDIR/calls.log"
  for g in video render www-data; do grep -qx "adduser derbynet-replay $g" "$BATS_TEST_TMPDIR/calls.log"; done
}

@test "postinst locks down an existing conf" {
  echo "timer_password = x" > "$DERBYNET_REPLAY_ROOT/etc/derbynet-replay.conf"
  run sh "$POSTINST" configure
  [ "$status" -eq 0 ]
  grep -q "chown root:derbynet-replay .*derbynet-replay.conf" "$BATS_TEST_TMPDIR/calls.log"
  [ "$(stat -c %a "$DERBYNET_REPLAY_ROOT/etc/derbynet-replay.conf")" = 640 ]
}

@test "postinst does not start or enable the units" {
  run sh "$POSTINST" configure
  ! grep -Eq "systemctl (enable|start)" "$BATS_TEST_TMPDIR/calls.log"
}

@test "prerm remove disables, removes exactly our include line and reloads nginx" {
  sh "$POSTINST" configure
  cp "$SITE" "$BATS_TEST_TMPDIR/site.with"
  : > "$BATS_TEST_TMPDIR/calls.log"
  printf '#!/bin/sh\necho "ctl $*" >> "%s"\n' "$BATS_TEST_TMPDIR/calls.log" > "$DERBYNET_REPLAY_ROOT/usr/bin/derbynet-replay-ctl"
  chmod +x "$DERBYNET_REPLAY_ROOT/usr/bin/derbynet-replay-ctl"
  run sh "$PRERM" remove
  [ "$status" -eq 0 ]
  [ "$(includes)" = 0 ]
  diff <(grep -v 'replay-websocket' "$BATS_TEST_TMPDIR/site.with") "$SITE"
  grep -qx "ctl disable" "$BATS_TEST_TMPDIR/calls.log"
  grep -qx "nginx -s reload" "$BATS_TEST_TMPDIR/calls.log"
  [ ! -L "$DERBYNET_REPLAY_ROOT/usr/bin/derbynet-replay" ]
}

@test "prerm leaves everything alone on upgrade" {
  sh "$POSTINST" configure
  : > "$BATS_TEST_TMPDIR/calls.log"
  run sh "$PRERM" upgrade
  [ "$status" -eq 0 ]
  [ "$(includes)" = 1 ]
  [ ! -s "$BATS_TEST_TMPDIR/calls.log" ]
}

@test "prerm remove survives a failing ctl" {
  sh "$POSTINST" configure
  printf '#!/bin/sh\nexit 3\n' > "$DERBYNET_REPLAY_ROOT/usr/bin/derbynet-replay-ctl"
  chmod +x "$DERBYNET_REPLAY_ROOT/usr/bin/derbynet-replay-ctl"
  run sh "$PRERM" remove
  [ "$status" -eq 0 ]
  [ "$(includes)" = 0 ]
}

# The server package's scripts do too much to run whole under bats (PHP ini,
# service restarts), so the nginx steps are cut out of the real scripts by
# their section markers and run against the fake root.
server_nginx_steps() {
  local d="$BATS_TEST_DIRNAME/../../../installer/debian/server"
  {
    sed -n '/^######## Undo edit to default nginx site/,/^sed -i/p' "$d/prerm"
    sed -n '/^######### Add derbynet location clause/,/^######## Enable SSL/p' "$d/postinst" | sed '$d'
  } | sed "s#/etc/nginx#$DERBYNET_REPLAY_ROOT/etc/nginx#g" > "$BATS_TEST_TMPDIR/server-steps.sh"
}

@test "a server upgrade (prerm, then postinst) restores its include and keeps ours" {
  sh "$POSTINST" configure
  # the server include was there before ours (setup fixture); both present now
  [ "$(grep -c 'include derbynet/location.snippet;' "$SITE")" = 1 ]
  [ "$(includes)" = 1 ]
  server_nginx_steps
  run sh "$BATS_TEST_TMPDIR/server-steps.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'include derbynet/location.snippet;' "$SITE")" = 1 ]
  [ "$(includes)" = 1 ]
  grep -n 'derbynet/' "$SITE" | cut -d: -f2- | tr -d '\t' | grep -q 'include derbynet/location.snippet'
  # and a replay configure afterwards (the derby-update order) stays quiet
  run sh "$POSTINST" configure
  [[ "$output" != *WARNING* ]]
}

@test "the server postinst step re-adds its include when only ours is present" {
  sh "$POSTINST" configure
  sed -i '/include derbynet\/location.snippet;/d' "$SITE"
  [ "$(includes)" = 1 ]
  server_nginx_steps
  # only the postinst half
  sed -n '/^######### Add derbynet location clause/,$p' "$BATS_TEST_TMPDIR/server-steps.sh" > "$BATS_TEST_TMPDIR/post.sh"
  run sh "$BATS_TEST_TMPDIR/post.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'include derbynet/location.snippet;' "$SITE")" = 1 ]
  [ "$(includes)" = 1 ]
}

@test "replay postinst warns when the server include is missing" {
  sed -i '/include derbynet\/location.snippet;/d' "$SITE"
  run sh "$POSTINST" configure
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARNING"* ]]
  [[ "$output" == *"derby-update"* ]]
  [ "$(includes)" = 1 ]
}
