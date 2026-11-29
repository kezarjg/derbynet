#!/usr/bin/env bats

load helpers

setup() {
  setup_common
  source "$BATS_TEST_DIRNAME/../derby-update"
}

@test "asset_url latest uses the latest/download path" {
  run asset_url latest derbynet-server-venue.deb
  [ "$status" -eq 0 ]
  [ "$output" = "https://github.com/kezarjg/derbynet/releases/latest/download/derbynet-server-venue.deb" ]
}

@test "asset_url with a tag uses download/TAG" {
  run asset_url venue-1866-ab12cd3 derby-update
  [ "$output" = "https://github.com/kezarjg/derbynet/releases/download/venue-1866-ab12cd3/derby-update" ]
}

@test "fetch_release returns the verified deb path" {
  publish_fixture 11.0-1866+kezar.ab12cd3
  stub_curl_fixtures
  dest="$BATS_TEST_TMPDIR/dl"; mkdir -p "$dest"
  run fetch_release latest "$dest"
  [ "$status" -eq 0 ]
  [ "$output" = "$dest/derbynet-server-venue.deb" ]
  [ "$(dpkg-deb -f "$output" Version)" = "11.0-1866+kezar.ab12cd3" ]
}

@test "fetch_release rejects a checksum mismatch and leaves no deb" {
  publish_fixture 11.0-1866+kezar.ab12cd3
  echo "0000000000000000000000000000000000000000000000000000000000000000  derbynet-server-venue.deb" > "$FIXTURES/derbynet-server-venue.deb.sha256"
  stub_curl_fixtures
  dest="$BATS_TEST_TMPDIR/dl"; mkdir -p "$dest"
  run fetch_release latest "$dest"
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$dest")" ]
}

@test "fetch_release fails cleanly when the download fails" {
  stub curl 'exit 22'
  dest="$BATS_TEST_TMPDIR/dl"; mkdir -p "$dest"
  run fetch_release latest "$dest"
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$dest")" ]
}

@test "cmd_status reports installed: none when the server is not installed" {
  publish_fixture 11.0-1866+kezar.ab12cd3
  stub_curl_fixtures
  stub dpkg-query 'exit 1'
  run cmd_status
  [[ "$output" == *"installed: none"* ]]
  [[ "$output" == *"latest: 11.0-1866+kezar.ab12cd3"* ]]
}
