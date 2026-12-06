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
  export DERBY_HEALTH_TRIES=1
  export DERBY_CONFIG_DIR="$BATS_TEST_TMPDIR/data/local"
  mkdir -p "$BATS_TEST_TMPDIR/data/lib" "$BATS_TEST_TMPDIR/data/local"
}

# stub NAME BODY: put a fake executable NAME first on PATH.
stub() {
  printf '#!/bin/bash\n%s\n' "$2" > "$BATS_TEST_TMPDIR/bin/$1"
  chmod +x "$BATS_TEST_TMPDIR/bin/$1"
  hash -r   # forget cached paths, so a stub made after a real call still wins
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

# make_deb VERSION OUTFILE [PACKAGE]: build a real minimal .deb (default
# package derbynet-server).
make_deb() {
  local pkg="${3:-derbynet-server}" d="$BATS_TEST_TMPDIR/debroot-${3:-derbynet-server}-$1"
  mkdir -p "$d/DEBIAN"
  printf 'Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: test <t@example.com>\nDescription: test package\n' "$pkg" "$1" > "$d/DEBIAN/control"
  dpkg-deb -Zgzip --build "$d" "$2" >/dev/null
}

# publish_fixture VERSION: stable-named .deb + matching .sha256 in $FIXTURES.
publish_fixture() {
  make_deb "$1" "$FIXTURES/derbynet-server-venue.deb"
  (cd "$FIXTURES" && sha256sum derbynet-server-venue.deb > derbynet-server-venue.deb.sha256)
}

# publish_replay_fixture VERSION: the replay package, as the workflow names it.
publish_replay_fixture() {
  make_deb "$1" "$FIXTURES/derbynet-replay-venue.deb" derbynet-replay
  (cd "$FIXTURES" && sha256sum derbynet-replay-venue.deb > derbynet-replay-venue.deb.sha256)
}

# curl stub for a whole update run: localhost URLs answer like a DerbyNet
# server (poll body from $POLL_BODY; set HEALTH_FAIL=1 to make it fail),
# everything else is served from $FIXTURES.
stub_curl_venue() {
  export POLL_BODY="${POLL_BODY:-{\"timer-state\":{\"state\":2\}\}}"
  stub curl 'out=""; url=""; fmt=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift;;
    -w) fmt="$2"; shift;;
    -m) shift;;
    -*) ;;
    *) url="$1";;
  esac; shift
done
emit() { if [ -n "$out" ]; then printf "%s" "$1" > "$out"; else printf "%s\n" "$1"; fi; }
case "$url" in
  *localhost*)
    [ -n "${HEALTH_FAIL:-}" ] && exit 22
    if [ -n "${SETUP_REDIRECT:-}" ]; then
      emit ""
      [ -n "$fmt" ] && printf "302 http://localhost/derbynet/setup.php"
      exit 0
    fi
    case "$url" in *query=poll*) emit "$POLL_BODY";; *) emit "<html>derbynet</html>";; esac
    [ -n "$fmt" ] && printf "200 "
    exit 0;;
esac
f="$FIXTURES/${url##*/}"
[ -f "$f" ] || exit 22
if [ -n "$out" ]; then cp "$f" "$out"; else cat "$f"; fi'
}

# Installed-package and apt stubs backed by files in the test dir: "installed"
# is the derbynet-server version, "replay-installed" the derbynet-replay one
# (absent file = not installed); "replay-abbrev" overrides its dpkg status
# abbreviation (default "ii ").
stub_dpkg_and_apt() {
  stub dpkg-query 'case "$*" in
  *derbynet-replay*)
    [ -f "$BATS_TEST_TMPDIR/replay-installed" ] || exit 1
    ab="$(cat "$BATS_TEST_TMPDIR/replay-abbrev" 2>/dev/null || echo "ii ")"
    case "$*" in
      *Version*) printf "%s|%s" "$ab" "$(cat "$BATS_TEST_TMPDIR/replay-installed")";;
      *) printf "%s" "$ab";;
    esac;;
  *)
    [ -f "$BATS_TEST_TMPDIR/installed" ] || exit 1
    cat "$BATS_TEST_TMPDIR/installed";;
esac'
  stub apt-get 'echo "$*" >> "$BATS_TEST_TMPDIR/apt.log"'
}
