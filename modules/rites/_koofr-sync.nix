# `koofr-sync`: the NAS container's nightly copy of the borg repositories to Koofr
# (modules/rites/borg-nas.nix, docs/manual.md "Backups"). Shared with the VM test
# (./_borgbackup-test.nix), which runs it against a local rclone remote.
# (Underscore prefix: import-tree would otherwise load it as a flake module.)
#
# Started as root (`docker exec borg-nas koofr-sync`); hands rclone.conf to the
# borg user and continues as that user: borg's umask is 0077, and a segment
# written by root under `with-lock` would be unreadable to the `borg serve` of the
# next backup. Per repository:
#   1. `borg check --repository-only` (keyless; CRCs and index). A damaged
#      repository is NOT mirrored, so a bad disk, a wrong `rm` or ransomware on
#      the NAS can't overwrite the good copy on Koofr. The run fails and alerts.
#   2. `borg with-lock` + `rclone sync` to <remote>:borg/<machine>, lock files left
#      out. Files the sync replaces or deletes move to
#      <remote>:borg-old/<day of the run>/<machine>.
# Then the borg-old/<day> directories older than `retentionDays` are purged, by
# their name: a moved file keeps its old modification time, so an mtime-based
# cleanup would delete a years-old segment the same night it was displaced.
#
# Bounded: one run at a time (flock; a first upload can outlast a day), and the
# whole run stops after 20 h; a repository it can't finish counts as failed.
# Writes koofr_sync_* metrics to $STATUS_DIR (default /status); KOOFR_REMOTE
# (default koofr) names the rclone remote.
{
  pkgs,
  nas,
  koofrStatus,
  retentionDays ? 30,
}:
pkgs.writeShellApplication {
  name = "koofr-sync";
  runtimeInputs = with pkgs; [
    borgbackup
    coreutils
    findutils
    gnused
    jq
    rclone
    util-linux
  ];
  text = ''
    run=/run/borg-nas/koofr-sync
    if [ "$(id -u)" = 0 ]; then
      install -d -m 0700 -o ${nas.user} -g ${nas.user} "$run"
      install -m 0600 -o ${nas.user} -g ${nas.user} /config/rclone/rclone.conf "$run/rclone.conf"
      exec setpriv --reuid=${nas.user} --regid=${nas.user} --init-groups -- "$0" "$@"
    fi
    export HOME=/home/${nas.user} RCLONE_CONFIG=$run/rclone.conf
    # Never wait for an answer: there is no terminal. check and with-lock read no
    # key and decrypt nothing, so the repository-trust prompts protect nothing here.
    export BORG_RELOCATED_REPO_ACCESS_IS_OK=yes BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK=yes

    exec 9>"$run/lock"
    if ! flock -n 9; then
      echo "koofr-sync: the previous run is still going; not starting another" >&2
      exit 75
    fi

    remote=''${KOOFR_REMOTE:-koofr}
    status_dir=''${STATUS_DIR:-/status}
    prom=$status_dir/${koofrStatus.file}
    day=$(date -u +%F)
    log=/var/log/borg-nas/koofr-sync-$day.log
    exec > >(tee -a "$log") 2>&1 </dev/null

    start=$(date +%s)
    deadline=$((start + 20 * 3600))
    rc=0 repos=0
    echo "koofr-sync: start $(date -u +%FT%TZ)"
    for repo in ${nas.base}/*/; do
      repo=''${repo%/}
      [ -f "$repo/config" ] || continue
      machine=$(basename "$repo")
      repos=$((repos + 1))
      left=$((deadline - $(date +%s)))
      if [ "$left" -le 60 ]; then
        echo "koofr-sync: $machine: out of time, not copied" >&2
        rc=1
        continue
      fi
      echo "koofr-sync: $machine: check"
      if ! timeout -k 60 "$left" borg check --repository-only --lock-wait 3600 "$repo"; then
        echo "koofr-sync: $machine: borg check FAILED; the Koofr copy is left as it was" >&2
        rc=1
        continue
      fi
      left=$((deadline - $(date +%s)))
      echo "koofr-sync: $machine: sync"
      if ! timeout -k 60 "$left" borg with-lock --lock-wait 3600 "$repo" \
        rclone sync "$repo" "$remote:borg/$machine" \
          --backup-dir "$remote:borg-old/$day/$machine" \
          --exclude "/lock.exclusive/**" --exclude "/lock.roster" --delete-excluded \
          --transfers 4 --stats-one-line --stats 0 -v; then
        echo "koofr-sync: $machine: sync FAILED" >&2
        rc=1
      fi
    done
    if [ "$repos" -eq 0 ]; then
      echo "koofr-sync: no repositories under ${nas.base}" >&2
      rc=1
    fi

    # Superseded files are kept ${toString retentionDays} days from the day they were
    # displaced (the directory name), then purged. borg-old only exists once a sync
    # has replaced something.
    cutoff=$(date -u -d "${toString retentionDays} days ago" +%F)
    if old=$(rclone lsf --dirs-only "$remote:borg-old" 2>/dev/null); then
      while IFS= read -r d; do
        d=''${d%/}
        if [[ $d =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && [[ $d < $cutoff ]]; then
          echo "koofr-sync: purging borg-old/$d"
          rclone purge "$remote:borg-old/$d" || rc=1
        fi
      done <<<"$old"
    fi
    about=$(rclone about "$remote:" --json 2>/dev/null || true)
    find /var/log/borg-nas -name 'koofr-sync-*.log' -mtime +30 -delete || true

    now=$(date +%s)
    last_success=$(sed -n 's/^koofr_sync_last_success_timestamp_seconds //p' "$prom" 2>/dev/null || true)
    if [ "$rc" -eq 0 ]; then last_success=$now; fi
    {
      echo '# HELP koofr_sync_last_run_timestamp_seconds When the Koofr sync last finished.'
      echo '# TYPE koofr_sync_last_run_timestamp_seconds gauge'
      echo "koofr_sync_last_run_timestamp_seconds $now"
      echo '# HELP koofr_sync_last_exit_status Result of the last Koofr sync (0 = every repository checked and copied).'
      echo '# TYPE koofr_sync_last_exit_status gauge'
      echo "koofr_sync_last_exit_status $rc"
      echo '# HELP koofr_sync_last_duration_seconds How long the last Koofr sync took.'
      echo '# TYPE koofr_sync_last_duration_seconds gauge'
      echo "koofr_sync_last_duration_seconds $((now - start))"
      echo '# HELP koofr_sync_repositories Repositories the last Koofr sync found.'
      echo '# TYPE koofr_sync_repositories gauge'
      echo "koofr_sync_repositories $repos"
      if [ -n "$last_success" ]; then
        echo '# HELP koofr_sync_last_success_timestamp_seconds When the Koofr sync last copied every repository.'
        echo '# TYPE koofr_sync_last_success_timestamp_seconds gauge'
        echo "koofr_sync_last_success_timestamp_seconds $last_success"
      fi
      if [ -n "$about" ]; then
        used=$(jq -r '.used // empty' <<<"$about")
        total=$(jq -r '.total // empty' <<<"$about")
        if [ -n "$used" ] && [ -n "$total" ]; then
          echo '# HELP koofr_sync_used_bytes Space used on Koofr.'
          echo '# TYPE koofr_sync_used_bytes gauge'
          echo "koofr_sync_used_bytes $used"
          echo '# HELP koofr_sync_total_bytes Koofr quota.'
          echo '# TYPE koofr_sync_total_bytes gauge'
          echo "koofr_sync_total_bytes $total"
        fi
      fi
    } > "$prom.tmp"
    chmod 0644 "$prom.tmp"
    mv "$prom.tmp" "$prom"
    echo "koofr-sync: done, exit $rc, $repos repositories, $((now - start)) s"
    exit "$rc"
  '';
}
