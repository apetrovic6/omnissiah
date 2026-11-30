# Alerts for the backups (README "Backups", HOM-24), all to the phone through the
# `notify: phone` route (./default.nix), like ./hermes-alerts.nix.
#
# Sources, all textfile metrics on clan machines' node exporters (scrape jobs
# `<host>-node` from ./nodes.nix):
#   - borgbackup_* from each client's borg job (modules/rites/_borgbackup-client.nix),
#     clients listed in cartographa `backup.clients`;
#   - koofr_sync_* from the NAS container's Koofr sync, copied in by
#     `backup.koofrStatus.reader` (modules/rites/borg-nas.nix).
#
# Each pair is failed (a run went wrong), stale (nothing good for 30 h, which also
# catches a job that stopped running), and missing (never reported: not deployed,
# a reboot without persistence, the reader not reading). Missing waits 26 h, so
# rules that land before a machine's first nightly run don't page.
{ ... }: {
  nixidy.envs.prod.apps.prometheus-backup-alerts =
    { cartographa, ... }:
    let
      namespace = "observability";
      inherit (cartographa.backup) clients koofrStatus;
      job = host: ''job="${host}-node"'';
      phone = {
        severity = "warning";
        notify = "phone";
      };
      staleSeconds = toString (30 * 3600);
      restore = "README \"Backups\"";
    in
    {
      applications.prometheus-grafana.resources.prometheusRules.backups = {
        metadata = {
          inherit namespace;
          # spec.ruleSelector = matchLabels {release = kube-prometheus-stack}.
          labels = {
            release = "kube-prometheus-stack";
          };
        };
        spec.groups = [
          {
            name = "backups.borg";
            rules = [
              {
                alert = "BorgBackupFailed";
                # The metric covers borg itself; the unit state also covers a failed
                # pre-backup command (e.g. a SQLite copy), after which borg never ran,
                # and a run stopped by a timeout. `max by (instance)`: one alert per
                # machine, not one per branch (their label sets differ).
                expr = ''max by (instance) (borgbackup_last_exit_status != 0 or node_systemd_unit_state{name="borgbackup-job-nas.service",state="failed"} == 1)'';
                "for" = "5m";
                labels = phone;
                annotations = {
                  summary = "A nightly borg backup failed on {{ $labels.instance }}";
                  description = "The last borgbackup-job-nas run on {{ $labels.instance }} failed. `journalctl -u borgbackup-job-nas` there says why: a pre-backup command (SQLite copy, service stop), the NAS container unreachable (port ${toString cartographa.backup.nas.port}), a lock held past 15 min by the Koofr sync, a timeout (pre-backup 30 min, borg 3 h: a stalled NAS), or the repository. Fix, then `systemctl start borgbackup-job-nas`. See ${restore}.";
                };
              }
              {
                alert = "BorgBackupStale";
                expr = "time() - borgbackup_last_success_timestamp_seconds > ${staleSeconds}";
                "for" = "30m";
                labels = phone;
                annotations = {
                  summary = "No successful borg backup from {{ $labels.instance }} for 30 hours";
                  description = "{{ $labels.instance }} last backed up successfully more than 30 hours ago. Either its job keeps failing (see BorgBackupFailed) or it no longer runs: `systemctl list-timers borgbackup-job-nas` on {{ $labels.instance }}.";
                };
              }
              {
                # borg only warns about a backup path that does not exist, and the
                # job ignores warnings (modules/rites/_borgbackup-client.nix), so the
                # run counts as a success without it.
                alert = "BorgBackupPathMissing";
                expr = "borgbackup_missing_paths > 0";
                "for" = "5m";
                labels = phone;
                annotations = {
                  summary = "{{ $value }} backup folder(s) missing on {{ $labels.instance }}";
                  description = "The last borg run on {{ $labels.instance }} could not find {{ $value }} of its clan.core.state folders, so the archive lacks them although the run succeeded. `journalctl -u borgbackup-job-nas | grep 'does not exist'` there names them: a service that moved its data, or a typo in a new state.";
                };
              }
            ]
            ++ map (host: {
              alert = "BorgBackupMissing";
              expr = "absent(borgbackup_last_success_timestamp_seconds{${job host}})";
              "for" = "26h";
              labels = phone // {
                instance = host;
              };
              annotations = {
                summary = "${host} has never reported a successful borg backup";
                description = "${host} is a backup client (cartographa backup.clients) but its node exporter has no borgbackup_last_success_timestamp_seconds: not deployed with the backup yet, its vars not generated, the textfile directory not persisted, or no run has ever succeeded. `systemctl status borgbackup-job-nas` on ${host}.";
              };
            }) (builtins.attrNames clients);
          }
          {
            name = "backups.koofr";
            rules = [
              {
                alert = "KoofrSyncFailed";
                expr = "koofr_sync_last_exit_status != 0";
                "for" = "5m";
                labels = phone;
                annotations = {
                  summary = "The nightly copy of the NAS backups to Koofr failed";
                  description = "The Koofr sync in the NAS's borg-nas container did not copy every repository. Its log is /volume1/borg/logs/koofr-sync-<date>.log on the NAS. 'borg check FAILED' means a damaged repository on the NAS, which was deliberately not copied: follow README \"Backups\" > \"Koofr sync failed\" and never start with `--repair`. Otherwise rerun with `docker exec borg-nas koofr-sync` (DSM, as root). See ${restore}.";
                };
              }
              {
                # The sync only fails when it finds no repository at all; one
                # repository gone (deleted, or its config lost) shows only here.
                alert = "KoofrSyncRepositoryMissing";
                expr = "koofr_sync_repositories < ${toString (builtins.length (builtins.attrNames clients))}";
                "for" = "1h";
                labels = phone;
                annotations = {
                  summary = "The Koofr sync found {{ $value }} borg repositories, expected ${toString (builtins.length (builtins.attrNames clients))}";
                  description = "The last Koofr sync found fewer repositories under /volume1/borg/repos on the NAS than there are backup clients (cartographa backup.clients: ${builtins.concatStringsSep ", " (builtins.attrNames clients)}). A client that has never backed up has no repository yet; otherwise one was deleted or lost its config. The last copy of a deleted one stays on Koofr (koofr:borg/<machine>); if a new repository replaces it, the next sync moves the old files to koofr:borg-old/<date> for 30 days. See ${restore}.";
                };
              }
              {
                alert = "KoofrSyncStale";
                expr = "time() - koofr_sync_last_success_timestamp_seconds > ${staleSeconds}";
                "for" = "30m";
                labels = phone;
                annotations = {
                  summary = "No successful Koofr sync for 30 hours";
                  description = "The off-site copy is more than 30 hours old. Either the sync keeps failing (see KoofrSyncFailed), the DSM Task Scheduler job no longer runs, the container is down, or ${koofrStatus.reader} cannot read ${koofrStatus.mountPoint}/${koofrStatus.subdir}/${koofrStatus.file} (`systemctl status koofr-sync-status` there).";
                };
              }
              {
                alert = "KoofrSyncMissing";
                expr = "absent(koofr_sync_last_success_timestamp_seconds{${job koofrStatus.reader}})";
                "for" = "26h";
                labels = phone // {
                  instance = koofrStatus.reader;
                };
                annotations = {
                  summary = "The Koofr sync has never reported success";
                  description = "${koofrStatus.reader} exports no koofr_sync_last_success_timestamp_seconds: the sync never succeeded, it writes its status elsewhere than ${koofrStatus.share}/${koofrStatus.subdir}, or koofr-sync-status.service on ${koofrStatus.reader} fails.";
                };
              }
              {
                alert = "KoofrQuotaHigh";
                expr = "koofr_sync_used_bytes / koofr_sync_total_bytes > 0.8";
                "for" = "1h";
                labels = phone;
                annotations = {
                  summary = "Koofr is {{ $value | humanizePercentage }} full";
                  description = "The off-site copy is near the Koofr quota. Append-only repositories only grow until the NAS compacts them (${restore}, \"Growth and compaction\"); koofr:borg-old holds 30 days of superseded files.";
                };
              }
            ];
          }
        ];
      };
    };
}
