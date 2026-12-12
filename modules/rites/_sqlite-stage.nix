# `sqlite-stage USER SRC DEST`: a consistent copy of every SQLite database under SRC,
# for a backup that must not stop the service writing them (docs/manual.md "Backups").
# (Underscore prefix: import-tree would otherwise load it as a flake module.)
#
# Copying a live database file (plus its -wal) can catch it mid-transaction; the
# online backup API (`sqlite3 .backup`) cannot. So the backup excludes the live
# files (`*.db`, `*.db-wal`, `*.db-shm`, `*.db-journal`) and takes this copy instead:
#   - DEST is recreated empty, owned by USER, 0700, and mirrors absolute paths
#     (/var/lib/hermes/.hermes/state.db -> DEST/var/lib/hermes/.hermes/state.db), so
#     a restore of both trees needs no renaming.
#   - Databases are found by their header ("SQLite format 3"), not their name, so a
#     database the service adds later is copied without a config change.
#   - Each copy runs AS USER: root opening a WAL database whose -shm does not exist
#     yet would create root-owned -wal/-shm files, and the service, running as USER,
#     could then no longer open its own database.
#   - Each copy must pass `PRAGMA quick_check`, or the script fails, and with it the
#     backup job (clan-core runs pre-backup commands before borg and aborts the job
#     on failure), which then alerts.
#   - A file named like a database that is not SQLite would be excluded from the
#     backup without being staged, so it is copied as is.
#
# Waits up to 30 s for a database lock (.timeout); the backup API restarts by itself
# when the source changes underneath it.
{ pkgs }:
pkgs.writeShellApplication {
  name = "sqlite-stage";
  runtimeInputs = with pkgs; [
    coreutils
    findutils
    sqlite
    util-linux
  ];
  text = ''
    if [ $# -ne 3 ]; then
      echo "usage: sqlite-stage USER SRC DEST" >&2
      exit 2
    fi
    user=$1 src=''${2%/} dest=''${3%/}
    # DEST is deleted first: insist on a dedicated name so a slip can't wipe data.
    case "$dest" in
      /*-backup-staging) ;;
      *)
        echo "sqlite-stage: DEST must be an absolute path ending in -backup-staging, got '$dest'" >&2
        exit 2
        ;;
    esac
    if [ ! -d "$src" ]; then
      echo "sqlite-stage: $src is not a directory" >&2
      exit 1
    fi
    group=$(id -gn "$user")

    rm -rf -- "$dest"
    install -d -m 0700 -o "$user" -g "$group" "$dest"

    as_user() { runuser -u "$user" -- "$@"; }

    # The file list first, so a failing find fails the script (in a process
    # substitution its exit status would be lost). -ignore_readdir_race: a file
    # the service renames or removes between readdir and stat is no error.
    list=$(mktemp)
    trap 'rm -f -- "$list"' EXIT
    find "$src" -ignore_readdir_race -xdev -type f -size +0 \
      ! -name '*-wal' ! -name '*-shm' ! -name '*-journal' -print0 > "$list"

    staged=0 copied=0
    while IFS= read -r -d "" f; do
      out=$dest$f
      # tr: bash warns about every NUL a command substitution drops.
      if [ "$(head -c 15 -- "$f" 2>/dev/null | tr -d '\000')" = "SQLite format 3" ]; then
        # .backup takes the path inside a quoted sqlite3 argument. Only databases
        # are refused: a quote in any other file name is fine.
        case "$f" in
          *"'"*)
            echo "sqlite-stage: refusing a database path with a single quote: $f" >&2
            exit 1
            ;;
        esac
        as_user mkdir -p -- "$(dirname -- "$out")"
        as_user sqlite3 -bail -cmd ".timeout 30000" "$f" ".backup '$out'"
        result=$(as_user sqlite3 "$out" "PRAGMA quick_check;")
        if [ "$result" != "ok" ]; then
          echo "sqlite-stage: quick_check of the copy of $f: $result" >&2
          exit 1
        fi
        staged=$((staged + 1))
      else
        case "$f" in
          *.db)
            as_user mkdir -p -- "$(dirname -- "$out")"
            as_user cp -p -- "$f" "$out"
            copied=$((copied + 1))
            ;;
        esac
      fi
    done < "$list"

    echo "sqlite-stage: $staged databases backed up, $copied non-SQLite *.db files copied, from $src to $dest"
  '';
}
