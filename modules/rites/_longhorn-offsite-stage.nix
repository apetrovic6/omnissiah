# `longhorn-offsite-stage SRC DEST CONFIG`: copy the Longhorn backups of chosen
# volumes from the NAS's backup target (SRC, mounted read-only) to a stable path
# for the borg job (docs/manual.md "App volumes off-site").
# (Underscore prefix: import-tree would otherwise load it as a flake module.)
#
# CONFIG is JSON, { "include": ["ns/pvc", ...], "skip": ["ns/pvc", "ns/*", ...] }.
#
# Longhorn keeps a volume's backups in `backupstore/volumes/<xx>/<yy>/<volume>/`:
# `volume.cfg` (whose KubernetesStatus label names the PVC), one
# `backups/backup_<name>.cfg` per backup listing its blocks, and the compressed
# blocks in `blocks/<aa>/<bb>/<checksum>.blk`. Blocks never change once written.
#   - A PVC is found by that label, never by the volume's uid. If a recreated PVC
#     left an older directory behind, the one with the newest backup is taken.
#   - New blocks are copied first, then the backup records, and surplus blocks go
#     last, so an interrupted copy still holds every older backup in full.
#   - Every block the newest backup lists must be in the copy and not empty.
#   - The layout under DEST is the backup target's own, so a restore only has to
#     put the directories back on an NFS share.
# A volume that fails keeps its previous timestamp in DEST/metrics.prom (the borg
# job publishes that file after a successful archive), the others still go
# through, and the run exits 1. So a timestamp that stops moving is the alert.
#
# A volume in neither list with a backup under three days old is reported as
# `longhorn_offsite_unclassified`: a new app is noticed, not silently left out.
{ pkgs }:
pkgs.writeShellApplication {
  name = "longhorn-offsite-stage";
  runtimeInputs = with pkgs; [
    coreutils
    findutils
    gnugrep
    jq
    rsync
  ];
  text = ''
    if [ $# -ne 3 ]; then
      echo "usage: longhorn-offsite-stage SRC DEST CONFIG" >&2
      exit 2
    fi
    src=''${1%/} dest=''${2%/} config=$3
    # Directories below DEST are deleted: insist on a dedicated name.
    case "$dest" in
      /*-backup-staging) ;;
      *)
        echo "longhorn-offsite-stage: DEST must be an absolute path ending in -backup-staging, got '$dest'" >&2
        exit 2
        ;;
    esac
    log() { echo "longhorn-offsite-stage: $*" >&2; }
    fail() {
      log "$*"
      exit 1
    }
    [ -d "$dest" ] || fail "$dest does not exist"
    volumes=backupstore/volumes
    [ -d "$src/$volumes" ] || fail "$src/$volumes does not exist (is the NAS share mounted?)"
    include=$(jq -er '.include[]' "$config")
    skip=$(jq -r '.skip[]' "$config")
    now=$(date +%s)
    umask 077

    shopt -s nullglob
    cfgs=("$src/$volumes"/*/*/*/volume.cfg)
    shopt -u nullglob
    [ "''${#cfgs[@]}" -gt 0 ] || fail "no volumes in $src/$volumes"

    # PVC -> its newest directory (relative), backup time and backup name.
    declare -A dir_of epoch_of backup_of
    for cfg in "''${cfgs[@]}"; do
      dir=''${cfg%/volume.cfg}
      if ! line=$(jq -er '
        ((.Labels.KubernetesStatus // "{}") | fromjson) as $k
        | [ (if (.LastBackupAt // "") == "" then 0 else (.LastBackupAt | fromdateiso8601) end),
            (if ($k.pvcName // "") == "" then "unknown/" + .Name else $k.namespace + "/" + $k.pvcName end),
            (if (.LastBackupName // "") == "" then "-" else .LastBackupName end) ]
        | @tsv' "$cfg"); then
        log "skipping $cfg: unreadable"
        continue
      fi
      IFS=$'\t' read -r epoch pvc backup <<<"$line"
      if [ "$epoch" -gt "''${epoch_of[$pvc]:--1}" ]; then
        epoch_of[$pvc]=$epoch
        dir_of[$pvc]=''${dir#"$src"/}
        backup_of[$pvc]=$backup
      fi
    done

    # DIR BACKUP. Explicit returns: errexit is off inside a condition.
    stage_volume() {
      local from="$src/$1" to="$dest/$1" record block blocks missing=0
      [ "$2" != - ] || { log "$1 has no completed backup"; return 1; }
      record="backups/backup_$2.cfg"
      [ -s "$from/$record" ] || { log "$from/$record does not exist"; return 1; }
      mkdir -p "$to/blocks" "$to/backups" || return 1
      local copy=(rsync -rt "--chmod=D0700,F0600")
      "''${copy[@]}" "$from/blocks/" "$to/blocks/" || return 1
      # By content: a rewritten record can keep its size and its mtime's second.
      "''${copy[@]}" --checksum --delete "$from/backups/" "$to/backups/" || return 1
      "''${copy[@]}" --checksum "$from/volume.cfg" "$to/volume.cfg" || return 1
      blocks=$(jq -er '(.Blocks // [])[].BlockChecksum' "$to/$record") \
        || { log "$to/$record lists no blocks"; return 1; }
      while IFS= read -r block; do
        [ -s "$to/blocks/''${block:0:2}/''${block:2:2}/$block.blk" ] || missing=$((missing + 1))
      done <<<"$blocks"
      if [ "$missing" -gt 0 ]; then
        log "$1: $missing blocks of backup $2 are missing from the copy"
        return 1
      fi
      "''${copy[@]}" --delete "$from/blocks/" "$to/blocks/" || return 1
    }

    metrics="$dest/metrics.prom"
    rc=0 not_found=0 stamps="" keep=""
    while IFS= read -r pvc; do
      if [ -z "''${dir_of[$pvc]:-}" ]; then
        log "$pvc has no backups on the NAS"
        rc=1 not_found=1
      elif stage_volume "''${dir_of[$pvc]}" "''${backup_of[$pvc]}"; then
        keep="$keep''${dir_of[$pvc]}"$'\n'
        stamps="''${stamps}longhorn_offsite_backup_timestamp_seconds{volume=\"$pvc\"} ''${epoch_of[$pvc]}"$'\n'
        log "$pvc: staged ''${backup_of[$pvc]}, $(((now - epoch_of[$pvc]) / 3600)) h old"
        continue
      else
        keep="$keep''${dir_of[$pvc]}"$'\n'
        log "$pvc: FAILED, its previous copy and timestamp stay"
        rc=1
      fi
      old=$(grep -sF "longhorn_offsite_backup_timestamp_seconds{volume=\"$pvc\"} " "$metrics" || true)
      if [ -n "$old" ]; then stamps="$stamps$old"$'\n'; fi
    done <<<"$include"

    # Directories of volumes no longer wanted (taken off the list, or replaced by
    # a recreated PVC); borg keeps them in its older archives. Not while a wanted
    # volume is missing from the NAS: this copy may then be the only one left.
    if [ "$not_found" -eq 0 ] && [ -d "$dest/$volumes" ]; then
      staged=$(find "$dest/$volumes" -mindepth 3 -maxdepth 3 -type d)
      while IFS= read -r dir; do
        [ -n "$dir" ] || continue
        if ! grep -qxF -- "''${dir#"$dest"/}" <<<"$keep"; then
          log "removing $dir: no longer selected"
          rm -rf -- "$dir"
        fi
      done <<<"$staged"
    fi

    unclassified=""
    while IFS= read -r pvc; do
      [ $((now - epoch_of[$pvc])) -lt $((3 * 86400)) ] || continue
      if ! grep -qxF -e "$pvc" -e "''${pvc%%/*}/*" <<<"$include"$'\n'"$skip"; then
        log "$pvc is backed up to the NAS but in neither list"
        unclassified="''${unclassified}longhorn_offsite_unclassified{volume=\"$pvc\"} 1"$'\n'
      fi
    done < <(printf '%s\n' "''${!epoch_of[@]}" | sort)

    {
      if [ -n "$stamps" ]; then
        echo '# HELP longhorn_offsite_backup_timestamp_seconds When the Longhorn backup in the last successful borg archive was taken.'
        echo '# TYPE longhorn_offsite_backup_timestamp_seconds gauge'
        printf '%s' "$stamps"
      fi
      if [ -n "$unclassified" ]; then
        echo '# HELP longhorn_offsite_unclassified A volume with recent Longhorn backups that is in neither the off-site nor the skip list.'
        echo '# TYPE longhorn_offsite_unclassified gauge'
        printf '%s' "$unclassified"
      fi
    } >"$metrics.tmp"
    mv -- "$metrics.tmp" "$metrics"
    exit "$rc"
  '';
}
