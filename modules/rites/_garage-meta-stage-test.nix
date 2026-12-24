# checks.garage-meta-stage: ./_garage-meta-stage.nix against fake local-path
# trees (HOM-251), no VM. Snapshots are real `VACUUM INTO` copies, like Garage's.
{ pkgs }:
let
  stage = import ./_garage-meta-stage.nix { inherit pkgs; };
in
pkgs.runCommand "garage-meta-stage-test"
  {
    nativeBuildInputs = [
      stage
      pkgs.sqlite
    ];
  }
  ''
    set -euo pipefail
    root=$PWD/garage
    dest=$PWD/garage-metadata-backup-staging
    infix=_garage-operator_metadata-garage-backup-
    pv=$root/pvc-2ef752d2-13a2-4f9d-9033-6949afb9bf2b_garage-operator_metadata-garage-backup-1
    maxAge=$((15 * 3600))
    now=$(date +%s)
    iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

    # A live database of about 2 MiB, and a snapshot of it at a given start
    # epoch, its db.sqlite last modified at another.
    sqlite3 live.db "PRAGMA journal_mode=WAL; CREATE TABLE t(x BLOB); WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) INSERT INTO t SELECT randomblob(1000) FROM n;" >/dev/null
    snapshot() { # PV START MTIME
      local d
      d="$1/snapshots/$(iso "$2")"
      mkdir -p "$d"
      sqlite3 live.db "VACUUM INTO '$d/db.sqlite'"
      touch -d "@$3" "$d/db.sqlite"
    }
    run() { garage-meta-stage "$root" "$infix" "$dest" "$maxAge"; }
    expect_fail() { # MESSAGE-PATTERN
      if run 2>err; then
        echo "expected failure ($1), it succeeded" >&2
        exit 1
      fi
      grep -q -- "$1" err || { echo "expected '$1' in:" >&2; cat err >&2; exit 1; }
    }
    staged() { sed -n "s/^$1=//p" "$dest/current/SNAPSHOT"; }

    mkdir -p "$pv" "$dest"
    echo key > "$pv/node_key"
    chmod 0600 "$pv/node_key"
    echo pub > "$pv/node_key.pub"
    echo layout > "$pv/cluster_layout"
    echo peers > "$pv/peer_list"
    # garage-main's dirs next to it are never picked.
    mkdir -p "$root/pvc-9a5027fa_garage-operator_metadata-garage-main-1/snapshots"
    mkdir -p "$root/pvc-ba63b7c1_garage-operator_data-garage-main-1"

    echo "== no snapshots dir yet"
    expect_fail "snapshots does not exist"

    echo "== happy path: newest complete snapshot, identity files"
    old=$((now - 9 * 3600))
    new=$((now - 2 * 3600))
    snapshot "$pv" "$old" $((old + 6))
    snapshot "$pv" "$new" $((new + 6))
    mkdir "$pv/snapshots/not-a-snapshot"
    run
    [ "$(staged name)" = "$(iso "$new")" ]
    [ "$(staged epoch)" = "$new" ]
    [ "$(staged size)" = "$(stat -c %s "$dest/current/db.sqlite")" ]
    [ "$(sqlite3 "$dest/current/db.sqlite" 'SELECT count(*) FROM t')" = 2000 ]
    [ "$(cat "$dest/current/node_key")" = key ]
    [ "$(stat -c %a "$dest/current/node_key")" = 600 ]
    [ -f "$dest/current/node_key.pub" ] && [ -f "$dest/current/cluster_layout" ] && [ -f "$dest/current/peer_list" ]
    [ ! -e "$dest/current/data_layout" ]
    [ ! -e "$dest/incoming" ] && [ ! -e "$dest/previous" ]

    echo "== newest still being written: falls back to the previous one"
    writing=$((now - 30))
    snapshot "$pv" "$writing" "$now"
    run
    [ "$(staged epoch)" = "$new" ]
    rm -r "$pv/snapshots/$(iso "$writing")"

    echo "== newest has no db.sqlite yet: falls back"
    mkdir "$pv/snapshots/$(iso $((now - 5)))"
    run
    [ "$(staged epoch)" = "$new" ]
    rm -r "$pv/snapshots/$(iso $((now - 5)))"

    echo "== corrupt newest: fails, the last good copy stays"
    bad=$((now - 3600))
    mkdir -p "$pv/snapshots/$(iso "$bad")"
    head -c 2000000 /dev/urandom > "$pv/snapshots/$(iso "$bad")/db.sqlite"
    touch -d "@$((bad + 6))" "$pv/snapshots/$(iso "$bad")/db.sqlite"
    expect_fail "could not read the copy\|quick_check"
    [ "$(staged epoch)" = "$new" ]
    [ ! -e "$dest/incoming" ]
    rm -r "$pv/snapshots/$(iso "$bad")"

    echo "== too small"
    small=$((now - 1800))
    mkdir -p "$pv/snapshots/$(iso "$small")"
    sqlite3 "$pv/snapshots/$(iso "$small")/db.sqlite" "CREATE TABLE t(x)"
    touch -d "@$((small + 6))" "$pv/snapshots/$(iso "$small")/db.sqlite"
    expect_fail "too small"
    rm -r "$pv/snapshots/$(iso "$small")"

    echo "== only a stale snapshot: fails, the last good copy stays"
    rm -r "$pv/snapshots/$(iso "$new")"
    maxAge=$((8 * 3600))
    expect_fail "9 h old (limit 8 h)"
    [ "$(staged epoch)" = "$new" ]
    maxAge=$((15 * 3600))
    run
    [ "$(staged epoch)" = "$old" ]

    echo "== no node_key: fails"
    mv "$pv/node_key" node_key.saved
    expect_fail "node_key does not exist"
    mv node_key.saved "$pv/node_key"

    echo "== two garage-backup PV dirs: fails"
    pv2=$root/pvc-a3a96e68_garage-operator_metadata-garage-backup-storage-3-0
    mkdir -p "$pv2/snapshots"
    expect_fail "expected exactly one directory"
    rm -r "$pv2"

    echo "== no PV dir at all: fails"
    mv "$pv" "$PWD/moved"
    expect_fail "found 0"
    mv "$PWD/moved" "$pv"

    echo "== a recreated PVC (new uid, new name) is found"
    pv3=$root/pvc-00000000-1111-2222-3333-444444444444_garage-operator_metadata-garage-backup-storage-4-0
    mv "$pv" "$pv3"
    run
    grep -q "^source=$pv3/" "$dest/current/SNAPSHOT"

    echo "== DEST and MAX_AGE are checked"
    if garage-meta-stage "$root" "$infix" "$PWD/elsewhere" "$maxAge" 2>/dev/null; then exit 1; fi
    if garage-meta-stage "$root" "$infix" "$dest" 15h 2>/dev/null; then exit 1; fi

    touch "$out"
  ''
