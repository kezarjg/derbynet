# shellcheck shell=bash
# Shared setup for derby-update / derby-bootstrap tests.

setup_common() {
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/fixtures"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export FIXTURES="$BATS_TEST_TMPDIR/fixtures"
  export DERBY_RELEASE_BASE="https://github.com/kezarjg/derbynet/releases"
  export DERBY_CACHE_DIR="$BATS_TEST_TMPDIR/cache"
  export DERBY_BACKUP_DIR="$BATS_TEST_TMPDIR/backups"
  export DERBY_DATA_DIRS="$BATS_TEST_TMPDIR/data/lib $BATS_TEST_TMPDIR/data/local"
  export DERBY_LOCAL_URL="http://localhost/derbynet"
  export DERBY_SBIN="$BATS_TEST_TMPDIR/sbin"
  mkdir -p "$BATS_TEST_TMPDIR/data/lib" "$BATS_TEST_TMPDIR/data/local"
}

# stub NAME BODY: put a fake executable NAME first on PATH.
stub() {
  printf '#!/bin/bash\n%s\n' "$2" > "$BATS_TEST_TMPDIR/bin/$1"
  chmod +x "$BATS_TEST_TMPDIR/bin/$1"
}

# curl stub that serves files from $FIXTURES by URL basename; exits 22 if absent.
stub_curl_fixtures() {
  stub curl 'out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift;; -*) ;; *) url="$1";; esac; shift
done
f="$FIXTURES/${url##*/}"
[ -f "$f" ] || exit 22
if [ -n "$out" ]; then cp "$f" "$out"; else cat "$f"; fi'
}

# make_deb VERSION OUTFILE: build a real minimal derbynet-server .deb.
make_deb() {
  local d="$BATS_TEST_TMPDIR/debroot-$1"
  mkdir -p "$d/DEBIAN"
  printf 'Package: derbynet-server\nVersion: %s\nArchitecture: all\nMaintainer: test <t@example.com>\nDescription: test package\n' "$1" > "$d/DEBIAN/control"
  dpkg-deb -Zgzip --build "$d" "$2" >/dev/null
}

# publish_fixture VERSION: stable-named .deb + matching .sha256 in $FIXTURES.
publish_fixture() {
  make_deb "$1" "$FIXTURES/derbynet-server-venue.deb"
  (cd "$FIXTURES" && sha256sum derbynet-server-venue.deb > derbynet-server-venue.deb.sha256)
}
