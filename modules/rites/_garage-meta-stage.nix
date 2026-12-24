# `garage-meta-stage ROOT PV_INFIX DEST MAX_AGE_SECONDS`: copy the newest complete
# Garage metadata snapshot, and the node's identity files, to a stable path for
# the borg job (HOM-251, docs/manual.md "Backups").
# (Underscore prefix: import-tree would otherwise load it as a flake module.)
#
# Garage (`metadata_auto_snapshot_interval`) writes `<metadata_dir>/snapshots/
# <UTC RFC 3339, seconds>/db.sqlite` with `VACUUM INTO`, in place and not
# atomically, and keeps the two newest by name (garage v2.6.0
# src/model/snapshot.rs, src/db/sqlite_adapter.rs). The metadata dir is a
# local-path PV, `ROOT/<pv>_<namespace>_<pvc>`, so its name carries the PV's uid:
#   - The PV directory is the one `ROOT/pvc-*PV_INFIX*` match, which must be
#     exactly one: a recreated PVC (new uid, or a new GarageNode's
#     `metadata-garage-backup-storage-N-0`) is found without a config change,
#     and a leftover second directory is an error rather than a guess.
#   - The snapshot is the newest whose name is a timestamp and whose db.sqlite
#     has not been modified for 120 s, so one `VACUUM INTO` is still writing is
#     skipped for the previous, complete one. Its age (from the name, which is
#     when it started) must be below MAX_AGE_SECONDS, and it must be over 1 MiB.
#   - The copy must match the source's size and mtime after copying, and pass
#     `PRAGMA quick_check`.
#   - node_key (required), node_key.pub, cluster_layout, data_layout and
#     peer_list are copied too. The GarageNode CR pins spec.nodeId, so a
#     restore needs the node's own key.
#   - The result goes to DEST/incoming, then replaces DEST/current. Any failure
#     leaves DEST/current as it was (the last good copy) and exits non-zero.
#     DEST/current/SNAPSHOT records name, epoch, size and source.
{ pkgs }:
pkgs.writeShellApplication {
  name = "garage-meta-stage";
  runtimeInputs = with pkgs; [
    coreutils
    findutils
    gnugrep
    sqlite
  ];
  text = ''
    if [ $# -ne 4 ]; then
      echo "usage: garage-meta-stage ROOT PV_INFIX DEST MAX_AGE_SECONDS" >&2
      exit 2
    fi
    root=''${1%/} infix=$2 dest=''${3%/} max_age=$4
    # Subdirectories of DEST are deleted: insist on a dedicated name.
    case "$dest" in
      /*-backup-staging) ;;
      *)
        echo "garage-meta-stage: DEST must be an absolute path ending in -backup-staging, got '$dest'" >&2
        exit 2
        ;;
    esac
    case "$max_age" in
      "" | *[!0-9]*)
        echo "garage-meta-stage: MAX_AGE_SECONDS must be a number, got '$max_age'" >&2
        exit 2
        ;;
    esac
    fail() {
      echo "garage-meta-stage: $*" >&2
      exit 1
    }
    [ -d "$dest" ] || fail "$dest does not exist"

    incoming="$dest/incoming"
    trap 'rm -rf -- "$incoming"' EXIT

    shopt -s nullglob
    pvs=("$root"/pvc-*"$infix"*)
    shopt -u nullglob
    if [ "''${#pvs[@]}" -ne 1 ]; then
      fail "expected exactly one directory matching $root/pvc-*$infix*, found ''${#pvs[@]}: ''${pvs[*]:-none}"
    fi
    pv=''${pvs[0]}
    snapdir="$pv/snapshots"
    [ -d "$snapdir" ] || fail "$snapdir does not exist (Garage writes its first snapshot 3 h after it starts)"

    now=$(date +%s)
    # The listing first, so a failing find fails the script.
    listing=$(find "$snapdir" -mindepth 1 -maxdepth 1 -type d -printf '%f\n')
    names=$(printf '%s\n' "$listing" \
      | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' \
      | sort -r || true)

    chosen=""
    for name in $names; do
      f="$snapdir/$name/db.sqlite"
      if [ ! -f "$f" ]; then
        echo "garage-meta-stage: skipping $name: no db.sqlite" >&2
        continue
      fi
      mtime=$(stat -c %Y "$f")
      if [ $((now - mtime)) -lt 120 ]; then
        echo "garage-meta-stage: skipping $name: modified $((now - mtime)) s ago, still being written" >&2
        continue
      fi
      chosen=$name
      break
    done
    [ -n "$chosen" ] || fail "no complete snapshot in $snapdir"

    src="$snapdir/$chosen/db.sqlite"
    epoch=$(date -u -d "$chosen" +%s)
    age=$((now - epoch))
    if [ "$age" -gt "$max_age" ]; then
      fail "newest complete snapshot $src is $((age / 3600)) h old (limit $((max_age / 3600)) h)"
    fi
    size=$(stat -c %s "$src")
    [ "$size" -gt 1048576 ] || fail "$src is too small ($size bytes)"
    [ -f "$pv/node_key" ] || fail "$pv/node_key does not exist"

    rm -rf -- "$incoming"
    install -d -m 0700 "$incoming"
    cp -- "$src" "$incoming/db.sqlite"
    after=$(stat -c '%s %Y' "$src")
    [ "$after" = "$size $mtime" ] || fail "$src changed while it was copied"
    copied=$(stat -c %s "$incoming/db.sqlite")
    [ "$copied" = "$size" ] || fail "the copy of $src has $copied bytes, expected $size"
    check=$(sqlite3 -readonly "$incoming/db.sqlite" 'PRAGMA quick_check;' 2>&1) \
      || fail "sqlite3 could not read the copy of $src: $check"
    [ "$check" = ok ] || fail "quick_check of the copy of $src: $check"

    for id in node_key node_key.pub cluster_layout data_layout peer_list; do
      if [ -f "$pv/$id" ]; then
        cp -p -- "$pv/$id" "$incoming/$id"
      fi
    done
    {
      echo "name=$chosen"
      echo "epoch=$epoch"
      echo "size=$size"
      echo "source=$src"
      echo "staged=$now"
    } > "$incoming/SNAPSHOT"

    rm -rf -- "$dest/previous"
    if [ -e "$dest/current" ]; then
      mv -- "$dest/current" "$dest/previous"
    fi
    if ! mv -- "$incoming" "$dest/current"; then
      if [ -e "$dest/previous" ]; then mv -- "$dest/previous" "$dest/current"; fi
      fail "could not move $incoming to $dest/current"
    fi
    rm -rf -- "$dest/previous"
    echo "garage-meta-stage: staged $chosen ($size bytes, $((age / 60)) min old) from $pv"
  '';
}
