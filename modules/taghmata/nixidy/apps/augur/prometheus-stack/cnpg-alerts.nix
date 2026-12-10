# CNPG alerts for the move to local-path (HOM-138).
#
# local-path is a plain directory on the node's /mnt/storage (WD SN700): no
# per-volume size cap, and no kubelet_volume_stats for hostPath volumes. A WAL
# that is not being recycled (an archive that keeps failing, a stale replication
# slot: the woodpecker incident reached 60 GB) grows into the disk that Garage,
# the Longhorn replicas, the slot images and swap share. These rules watch for
# exactly that, and must be live before memos, pocket-id and forgejo move
# (plan §7, owner decision 5).
#
# Plain PromQL over the CNPG exporter (PodMonitor from the cluster template) and
# node-exporter, so HOM-137 (VictoriaMetrics, VMRule) can port them unchanged.
#
# Measured on 2026-12-09 for the thresholds: pg_wal per instance 190-610 MB, the
# 7-day maximum 624 MB (yarr); `.ready` segments 7-day maximum 2; /mnt/storage
# free 1.09-1.17 TiB on terra/luna/sol.
#
# `cnpg_pg_stat_archiver_*` exists only on primaries; `cnpg_collector_pg_wal`
# and `cnpg_collector_pg_wal_archive_status` on every instance. The series carry
# namespace and pod; `job` is <namespace>/<cluster>.
#
# CNPGWalLarge/Huge are for clusters on local-path-cnpg. A cluster still on
# Longhorn has a 1 Gi WAL volume that fills (and stops Postgres) before pg_wal
# reaches 2 GiB, so there only the cause-level rules (slot inactive, archiving
# failing, backlog) give warning. The disk rules overlap the chart's
# NodeFilesystem* rules, which use other thresholds and do not page warnings.
#
# Follow-up, not done here: max_slot_wal_keep_size (e.g. 4GB) in the cluster
# template would bound the stale-slot case. It is unset on every cluster
# (wal_keep_size 512MB), and setting it in the template changes and restarts
# all of them, so it needs its own change. Failing archiving is not bounded by
# it either; only these alerts cover that.
{ ... }: {
  nixidy.envs.prod.apps.prometheus-cnpg-alerts =
    { ... }:
    let
      gib = n: toString (n * 1024 * 1024 * 1024);
      walSize = ''cnpg_collector_pg_wal{value="size"}'';
      storage = ''{job="node-exporter",mountpoint="/mnt/storage"}'';
      # node-exporter's instance is <ip>:9100; the join adds the node name.
      storageFreeRatio = ''
        (
          node_filesystem_avail_bytes${storage}
          /
          node_filesystem_size_bytes${storage}
        )
        * on (instance) group_left (nodename)
        node_uname_info{job="node-exporter"}
      '';
      # `notify: phone` routes a warning to ntfy (./default.nix); critical pages anyway.
      warning = {
        severity = "warning";
        notify = "phone";
      };
      critical = {
        severity = "critical";
      };
    in
    {
      applications.prometheus-grafana.resources.prometheusRules.cnpg = {
        metadata = {
          namespace = "observability";
          # spec.ruleSelector = matchLabels {release = kube-prometheus-stack}.
          labels = {
            release = "kube-prometheus-stack";
          };
        };
        spec.groups = [
          {
            name = "cnpg.wal";
            rules = [
              {
                alert = "CNPGWalLarge";
                expr = "${walSize} > ${gib 2}";
                "for" = "15m";
                labels = warning;
                annotations = {
                  summary = "pg_wal of {{ $labels.pod }} ({{ $labels.namespace }}) is above 2 GiB";
                  description = "pg_wal has held more than 2 GiB for 15 minutes ({{ $value | humanize1024 }}B; normal is under 0.7 GiB). Postgres is keeping WAL it should recycle: archiving failing (see CNPGWalArchivingFailing), or a replication slot whose standby is gone. `kubectl cnpg status <cluster> -n {{ $labels.namespace }} --context default`; on the primary `SELECT slot_name, active, pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) FROM pg_replication_slots`. On local-path-cnpg nothing caps the directory: it grows into /mnt/storage.";
                };
              }
              {
                alert = "CNPGWalHuge";
                expr = "${walSize} > ${gib 8}";
                "for" = "5m";
                labels = critical;
                annotations = {
                  summary = "pg_wal of {{ $labels.pod }} ({{ $labels.namespace }}) is above 8 GiB";
                  description = "pg_wal holds {{ $value | humanize1024 }}B and is growing. Find the cause as in CNPGWalLarge (archiving, a stale slot) before it fills the volume (Longhorn) or /mnt/storage (local-path-cnpg), which also holds Garage, the slot images and swap.";
                };
              }
            ];
          }
          {
            name = "cnpg.archiving";
            rules = [
              {
                # The last attempt failed: last_failed_time is -1 until the first
                # failure, so this is false on a primary that has never failed.
                alert = "CNPGWalArchivingFailing";
                expr = ''
                  cnpg_pg_stat_archiver_last_failed_time
                  >
                  cnpg_pg_stat_archiver_last_archived_time
                '';
                "for" = "10m";
                labels = warning;
                annotations = {
                  summary = "WAL archiving of {{ $labels.job }} is failing";
                  description = "The primary {{ $labels.pod }} failed its most recent archive_command and has not archived since, for over 10 minutes. Point-in-time recovery stops at the last archived segment and pg_wal keeps growing. Barman to garage-backup is the only CNPG backup path once a cluster is on local-path. `kubectl cnpg status <cluster> -n {{ $labels.namespace }} --context default` (Last Failed WAL) and the plugin-barman-cloud sidecar's log; check GarageClusterUnavailable and the ObjectStore credentials.";
                };
              }
              {
                alert = "CNPGWalArchiveBacklog";
                expr = ''cnpg_collector_pg_wal_archive_status{value="ready"} > 5'';
                "for" = "15m";
                labels = warning;
                annotations = {
                  summary = "{{ $labels.pod }} ({{ $labels.namespace }}) has {{ $value }} WAL segments waiting to be archived";
                  description = "More than 5 segments have been ready and not archived for 15 minutes (the 7-day maximum on 2026-12-09 was 2). Archiving is stuck or too slow; see CNPGWalArchivingFailing.";
                };
              }
              {
                # Barman to garage-backup is the only CNPG backup once Longhorn's
                # NFS backups go. Nightly schedules, so 36 h is one missed night
                # plus margin. The timestamp is 0 until a cluster's first
                # backup, so a cluster that never got one fires too. 30-day
                # backtest (2026-12-09): yarr reached 48 h once; every other
                # cluster stayed under 24 h.
                alert = "CNPGBackupTooOld";
                expr = ''
                  time() - max by (namespace, job) (barman_cloud_cloudnative_pg_io_last_available_backup_timestamp)
                  > 36 * 3600
                '';
                "for" = "1h";
                labels = warning;
                annotations = {
                  summary = "The last base backup of {{ $labels.job }} is older than 36 hours";
                  description = "No base backup newer than {{ $value | humanizeDuration }} is available in the ObjectStore. Check `kubectl --context default -n {{ $labels.namespace }} get scheduledbackups,backups.postgresql.cnpg.io` for failed or missing runs, and `kubectl cnpg status <cluster> -n {{ $labels.namespace }} --context default`. Without base backups the WAL archive cannot be restored from, and the retention window stops advancing.";
                };
              }
            ];
          }
          {
            name = "cnpg.slots";
            rules = [
              {
                # The cause behind most WAL growth (the woodpecker incident): a
                # slot on the primary whose standby is gone keeps every WAL
                # segment since. CNPG mirrors HA slots onto the standbys, where
                # they are always inactive, hence the primary-only filter.
                # 30-day backtest (5-minute samples): 8 primary slots were inactive
                # for 55 min to 8.7 h in total, an instance down or re-cloning. That
                # is real WAL retention too, so the rule would have fired.
                alert = "CNPGReplicationSlotInactive";
                expr = ''
                  cnpg_pg_replication_slots_active == 0
                  and on (namespace, pod)
                  cnpg_pg_replication_in_recovery == 0
                '';
                "for" = "30m";
                labels = warning;
                annotations = {
                  summary = "Slot {{ $labels.slot_name }} on primary {{ $labels.pod }} ({{ $labels.namespace }}) has been inactive for 30 minutes";
                  description = "The primary is keeping WAL for a standby that is not streaming. Is that instance down, Pending or re-cloning? `kubectl cnpg status <cluster> -n {{ $labels.namespace }} --context default`. If the instance no longer exists, CNPG should drop the slot; check `SELECT slot_name, active, pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) FROM pg_replication_slots` on the primary. With no max_slot_wal_keep_size, nothing bounds how much WAL it holds (CNPGWalLarge).";
                };
              }
            ];
          }
          {
            name = "cnpg.storage";
            rules = [
              {
                alert = "CNPGStorageDiskLow";
                expr = "${storageFreeRatio} < 0.20";
                "for" = "30m";
                labels = warning;
                annotations = {
                  summary = "/mnt/storage on {{ $labels.nodename }} is below 20% free";
                  description = "The SN700 holding local-path-cnpg (/mnt/storage/cnpg), Garage-main, Longhorn replicas, the slot images and swap has been below 20% free for 30 minutes ({{ $value | humanizePercentage }}). Look for a growing pg_wal (CNPGWalLarge) first: `sudo du -sh /mnt/storage/*` on the node.";
                };
              }
              {
                alert = "CNPGStorageDiskCritical";
                expr = "${storageFreeRatio} < 0.10";
                "for" = "10m";
                labels = critical;
                annotations = {
                  summary = "/mnt/storage on {{ $labels.nodename }} is below 10% free";
                  description = "{{ $value | humanizePercentage }} free. Postgres on local-path-cnpg stops (PANIC on a full pg_wal) when this fills, and so do Garage-main and the CI slots on this node.";
                };
              }
              {
                # A local-path-cnpg PVC is Pending for seconds while its pod
                # schedules (WaitForFirstConsumer). Pending for longer means the
                # provisioner refused it: most likely a node without a path in
                # local-path-config (only terra, luna, sol have one).
                alert = "CNPGLocalPathVolumePending";
                expr = ''
                  kube_persistentvolumeclaim_status_phase{phase="Pending"}
                  * on (namespace, persistentvolumeclaim) group_left ()
                  kube_persistentvolumeclaim_info{storageclass="local-path-cnpg"}
                  == 1
                '';
                "for" = "15m";
                labels = warning;
                annotations = {
                  summary = "PVC {{ $labels.namespace }}/{{ $labels.persistentvolumeclaim }} on local-path-cnpg is Pending";
                  description = "Pending for over 15 minutes. `kubectl --context default -n local-path-storage logs deploy/local-path-provisioner` says why; `config doesn't contain node` means the instance was scheduled outside terra/luna/sol. Nothing has been written; `kubectl cnpg destroy` the instance or revert the change that created it.";
                };
              }
            ];
          }
        ];
      };
    };
}
