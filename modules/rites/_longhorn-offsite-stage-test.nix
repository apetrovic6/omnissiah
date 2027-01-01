# checks.longhorn-offsite-stage: ./_longhorn-offsite-stage.nix against a fake
# Longhorn backup target, no VM.
{ pkgs }:
let
  stage = import ./_longhorn-offsite-stage.nix { inherit pkgs; };
in
pkgs.runCommand "longhorn-offsite-stage-test"
  {
    nativeBuildInputs = [
      stage
      pkgs.jq
      pkgs.prometheus.cli
    ];
  }
  ''
    set -euo pipefail
    src=$PWD/nas
    dest=$PWD/longhorn-offsite-backup-staging
    vols=backupstore/volumes
    now=$(date +%s)
    mkdir -p "$src/$vols" "$dest"
    echo '{"include":["forgejo/git","memos/data"],"skip":["yarr/*","searxng/cache"]}' >config.json

    # DIR PVC BACKUP AGE-HOURS BLOCK...: adds a backup to a volume.
    backup() {
      local v="$src/$vols/$1" pvc=$2 name=$3 at b
      at=$(date -u -d "@$((now - $4 * 3600))" +%Y-%m-%dT%H:%M:%SZ)
      shift 4
      mkdir -p "$v/backups" "$v/blocks"
      for b in "$@"; do
        mkdir -p "$v/blocks/''${b:0:2}/''${b:2:2}"
        echo "data $b" >"$v/blocks/''${b:0:2}/''${b:2:2}/$b.blk"
      done
      jq -n --arg n "$name" '{Name: $n, Blocks: ($ARGS.positional | map({BlockChecksum: .}))}' \
        --args "$@" >"$v/backups/backup_$name.cfg"
      jq -n --arg n "$(basename "$v")" --arg at "$at" --arg b "$name" --arg ns "''${pvc%/*}" --arg p "''${pvc#*/}" \
        '{Name: $n, LastBackupAt: $at, LastBackupName: $b,
          Labels: {KubernetesStatus: ({namespace: $ns, pvcName: $p} | tojson)}}' >"$v/volume.cfg"
    }
    run() { longhorn-offsite-stage "$src" "$dest" config.json; }
    expect_fail() { # MESSAGE
      if run 2>err; then
        echo "expected failure ($1), it succeeded" >&2
        exit 1
      fi
      grep -qF -- "$1" err || { echo "expected '$1' in:" >&2; cat err >&2; exit 1; }
    }
    stamp() { sed -n "s|^longhorn_offsite_backup_timestamp_seconds{volume=\"$1\"} ||p" "$dest/metrics.prom"; }
    unclassified() { sed -n 's|^longhorn_offsite_unclassified{volume="\(.*\)"} 1$|\1|p' "$dest/metrics.prom"; }

    git=aa/bb/pvc-git memos=cc/dd/pvc-memos

    echo "== nothing mounted"
    rm -r "$src/backupstore"
    expect_fail "is the NAS share mounted?"
    [ ! -e "$dest/metrics.prom" ]

    echo "== happy path: only the chosen volumes"
    backup "$git" forgejo/git b1 30 aaaa1111 aaaa2222
    backup "$git" forgejo/git b2 6 aaaa2222 bbbb3333
    backup "$memos" memos/data m1 6 cccc4444
    backup ee/ff/pvc-sonarr yarr/sonarr s1 6 dddd5555
    backup ee/00/pvc-cache searxng/cache c1 6 dddd6666
    backup ee/01/pvc-old retired/db o1 200 dddd7777
    run
    diff -r "$src/$vols/$git" "$dest/$vols/$git"
    diff -r "$src/$vols/$memos" "$dest/$vols/$memos"
    [ "$(find "$dest/$vols" -mindepth 3 -maxdepth 3 | wc -l)" = 2 ]
    [ "$(stamp forgejo/git)" = $((now - 6 * 3600)) ]
    [ -z "$(unclassified)" ]
    promtool check metrics <"$dest/metrics.prom"

    echo "== an expired backup and its blocks go, new ones arrive"
    rm "$src/$vols/$git/backups/backup_b1.cfg" "$src/$vols/$git/blocks/aa/aa/aaaa1111.blk"
    backup "$git" forgejo/git b3 1 bbbb3333 bbbb8888
    run
    diff -r "$src/$vols/$git" "$dest/$vols/$git"
    [ "$(stamp forgejo/git)" = $((now - 3600)) ]

    echo "== a new app in neither list is reported"
    backup ee/02/pvc-new newapp/files n1 6 dddd9999
    run
    [ "$(unclassified)" = newapp/files ]
    [ ! -e "$dest/$vols/ee/02" ]
    rm -r "$src/$vols/ee/02"

    echo "== a missing block: that volume keeps its old timestamp, the other goes on"
    backup "$git" forgejo/git b4 0 bbbb8888 eeee0000
    rm "$src/$vols/$git/blocks/ee/ee/eeee0000.blk"
    backup "$memos" memos/data m2 2 cccc4444 cccc5555
    expect_fail "1 blocks of backup b4 are missing"
    [ "$(stamp forgejo/git)" = $((now - 3600)) ]
    [ "$(stamp memos/data)" = $((now - 2 * 3600)) ]
    [ -s "$dest/$vols/$git/blocks/bb/bb/bbbb3333.blk" ]

    echo "== an empty block counts as missing"
    : >"$src/$vols/$git/blocks/ee/ee/eeee0000.blk"
    expect_fail "1 blocks of backup b4 are missing"
    backup "$git" forgejo/git b4 0 bbbb8888 eeee0000
    run
    [ "$(stamp forgejo/git)" = "$now" ]

    echo "== a recreated PVC: the directory with the newest backup, the old one goes"
    backup 11/22/pvc-memos2 memos/data r1 1 cccc7777
    run
    [ -s "$dest/$vols/11/22/pvc-memos2/volume.cfg" ]
    [ ! -e "$dest/$vols/$memos" ]

    echo "== a wanted volume gone from the NAS: its copy and timestamp stay"
    mv "$src/$vols/$git" saved
    expect_fail "forgejo/git has no backups on the NAS"
    [ -s "$dest/$vols/$git/volume.cfg" ]
    [ "$(stamp forgejo/git)" = "$now" ]
    mv saved "$src/$vols/$git"

    echo "== an unreadable volume.cfg elsewhere does not stop the run"
    mkdir -p "$src/$vols/99/99/pvc-broken"
    echo '{' >"$src/$vols/99/99/pvc-broken/volume.cfg"
    run

    echo "== DEST is checked"
    if longhorn-offsite-stage "$src" "$PWD/elsewhere" config.json 2>/dev/null; then exit 1; fi

    touch "$out"
  ''
