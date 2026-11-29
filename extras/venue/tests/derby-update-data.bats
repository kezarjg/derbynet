#!/usr/bin/env bats

load helpers

setup() {
  setup_common
  source "$BATS_TEST_DIRNAME/../derby-update"
  LIB="$BATS_TEST_TMPDIR/data/lib"
}

@test "racing_now is true while a heat is running (state 4)" {
  stub curl 'echo "{\"timer-state\":{\"state\":4}}"'
  run racing_now
  [ "$status" -eq 0 ]
}

@test "racing_now is true while a heat is staged (state 3)" {
  stub curl 'echo "{\"timer-state\":{\"state\":3}}"'
  run racing_now
  [ "$status" -eq 0 ]
}

@test "racing_now is false when the timer is idle (state 2)" {
  stub curl 'echo "{\"timer-state\":{\"state\":2}}"'
  run racing_now
  [ "$status" -eq 1 ]
}

@test "racing_now is false when the server returns HTML (not set up yet)" {
  stub curl 'echo "<html>setup</html>"'
  run racing_now
  [ "$status" -eq 1 ]
}

@test "racing_now is false when the server is unreachable" {
  stub curl 'exit 7'
  run racing_now
  [ "$status" -eq 1 ]
}

@test "backup_data captures a consistent copy of each SQLite database" {
  mkdir -p "$LIB/2026/Pack166"
  sqlite3 "$LIB/2026/Pack166/derbynet.sqlite3" "create table racers(id int); insert into racers values (1);"
  run backup_data
  [ "$status" -eq 0 ]
  [ -f "$output" ]
  x="$BATS_TEST_TMPDIR/x"; mkdir -p "$x"
  tar -xzf "$output" -C "$x"
  [ "$(sqlite3 "$x${LIB}/2026/Pack166/derbynet.sqlite3" 'select count(*) from racers')" = "1" ]
}

@test "backup_data succeeds when there are no databases yet" {
  echo hello > "$LIB/note.txt"
  run backup_data
  [ "$status" -eq 0 ]
  [ -f "$output" ]
  tar -tzf "$output" | grep -q 'note.txt'
}

@test "prune keeps only the newest KEEP files" {
  d="$BATS_TEST_TMPDIR/p"; mkdir -p "$d"
  for i in $(seq 1 22); do touch -d "-$((100 - i)) minutes" "$d/derbynet-$i.tar.gz"; done
  prune "$d" 'derbynet-*.tar.gz' 20
  [ "$(ls "$d" | wc -l)" -eq 20 ]
  [ ! -e "$d/derbynet-1.tar.gz" ]
  [ ! -e "$d/derbynet-2.tar.gz" ]
  [ -e "$d/derbynet-22.tar.gz" ]
}

@test "cmd_restore refuses while racing unless forced" {
  echo original > "$LIB/file.txt"
  backup="$(backup_data)"
  echo changed > "$LIB/file.txt"
  stub curl 'echo "{\"timer-state\":{\"state\":4}}"'
  DERBY_FORCE=0
  run cmd_restore "$backup"
  [ "$status" -eq 3 ]
  [ "$(cat "$LIB/file.txt")" = "changed" ]
}

@test "cmd_restore puts the backed-up data back and keeps a safety backup" {
  echo original > "$LIB/file.txt"
  backup="$(backup_data)"
  echo changed > "$LIB/file.txt"
  stub curl 'exit 7'
  stub systemctl 'exit 0'
  sleep 1
  run cmd_restore "$backup"
  [ "$status" -eq 0 ]
  [ "$(cat "$LIB/file.txt")" = "original" ]
  [ "$(ls "$DERBY_BACKUP_DIR"/derbynet-*.tar.gz | wc -l)" -eq 2 ]
}

@test "backup tarball holds only the data directories, never ./ or their parents" {
  echo x > "$LIB/file.txt"
  run backup_data
  [ "$status" -eq 0 ]
  ! tar -tzf "$output" | grep -qxE '\./?'
  # every entry lives under one of the data directories
  while read -r entry; do
    entry="/${entry#./}"
    ok=0
    for d in $DERBY_DATA_DIRS; do
      case "$entry" in "$d"|"$d"/*) ok=1;; esac
    done
    [ "$ok" -eq 1 ] || { echo "unexpected entry: $entry"; false; }
  done < <(tar -tzf "$output")
}

@test "backup keeps each database's mode" {
  mkdir -p "$LIB/race"
  sqlite3 "$LIB/race/derbynet.sqlite3" "create table t(i int);"
  chmod 0666 "$LIB/race/derbynet.sqlite3"
  run backup_data
  x="$BATS_TEST_TMPDIR/x"; mkdir -p "$x"
  tar -xpzf "$output" -C "$x"   # -p: as root (a real restore) modes are kept by default
  [ "$(stat -c %a "$x${LIB}/race/derbynet.sqlite3")" = "666" ]
}

@test "backup_data fails when a database cannot be copied" {
  mkdir -p "$LIB/race"
  sqlite3 "$LIB/race/derbynet.sqlite3" "create table t(i int);"
  stub sqlite3 'exit 1'
  run backup_data
  [ "$status" -ne 0 ]
  [ -z "$(ls -A "$DERBY_BACKUP_DIR" 2>/dev/null)" ]
}

@test "cmd_restore does not overwrite data when the safety backup fails" {
  echo original > "$LIB/file.txt"
  mkdir -p "$LIB/race"; /usr/bin/sqlite3 "$LIB/race/derbynet.sqlite3" "create table t(i int);"
  backup="$(backup_data)"
  echo changed > "$LIB/file.txt"
  stub curl 'exit 7'
  stub systemctl 'exit 0'
  stub sqlite3 'exit 1'
  run cmd_restore "$backup"
  [ "$status" -eq 6 ]
  [ "$(cat "$LIB/file.txt")" = "changed" ]
}
