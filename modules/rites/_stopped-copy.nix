# `stopped-copy UNIT SRC DEST [RSYNC-ARGS...]`: a copy of SRC taken while UNIT is
# stopped, for a service whose files are only consistent at rest (Home Assistant's
# .storage JSON). docs/manual.md "Backups". The backup then reads DEST, so the service is
# down for the seconds the local copy takes, not for the whole upload.
# (Underscore prefix: import-tree would otherwise load it as a flake module.)
#
#   - DEST is recreated, root-only (0700): it holds the service's secrets too.
#     Like sqlite-stage, it mirrors absolute paths (/var/lib/hass/x ->
#     DEST/var/lib/hass/x), so the copy keeps SRC's own owner and mode, and a
#     restore is `rsync -a DEST/<SRC>/ <SRC>/`.
#   - UNIT is started again whatever happens after the stop: on success, on a
#     failed copy, and on SIGTERM (the job's TimeoutStartSec,
#     modules/rites/_borgbackup-client.nix). bash runs an EXIT trap on a signal
#     only when the signal itself is trapped, hence the TERM/INT trap. The state's
#     postBackupScript starts UNIT once more as a last resort (SIGKILL).
#   - A failed start after a good copy fails the script, so the job fails and alerts.
#   - RSYNC-ARGS are passed to rsync, e.g. --exclude=/deps for what the service
#     rebuilds by itself.
{ pkgs }:
pkgs.writeShellApplication {
  name = "stopped-copy";
  runtimeInputs = with pkgs; [
    coreutils
    rsync
    systemd
  ];
  text = ''
    if [ $# -lt 3 ]; then
      echo "usage: stopped-copy UNIT SRC DEST [RSYNC-ARGS...]" >&2
      exit 2
    fi
    unit=$1 src=''${2%/} dest=''${3%/}
    shift 3
    # DEST is deleted first: insist on a dedicated name so a slip can't wipe data.
    case "$dest" in
      /*-backup-staging) ;;
      *)
        echo "stopped-copy: DEST must be an absolute path ending in -backup-staging, got '$dest'" >&2
        exit 2
        ;;
    esac
    if [ ! -d "$src" ]; then
      echo "stopped-copy: $src is not a directory" >&2
      exit 1
    fi

    rm -rf -- "$dest"
    install -d -m 0700 -o root -g root -- "$dest"
    mkdir -p -- "$dest$(dirname -- "$src")"

    restart() {
      if ! systemctl start -- "$unit"; then
        echo "stopped-copy: could not start $unit again" >&2
      fi
    }
    trap 'exit 143' TERM INT
    trap restart EXIT
    systemctl stop -- "$unit"
    start=$(date +%s)
    rsync -a --delete "$@" -- "$src/" "$dest$src/"
    trap - EXIT
    systemctl start -- "$unit"
    echo "stopped-copy: $src copied to $dest$src, $unit stopped for $(( $(date +%s) - start )) s"
  '';
}
