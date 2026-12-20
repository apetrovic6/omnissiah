# Etcd snapshot backups on the fabricators (docs/manual.md "Backups", HOM-163).
# Imported by roles.fabricator's nixosModule in modules/stc/_taghmata.nix, so only on
# control-plane nodes.
#
# What this adds to the HOM-24 client (modules/rites/_borgbackup-client.nix,
# imported through the borgbackup instance, modules/stc/borgbackup.nix):
#   - the RKE2 snapshots directory as a clan.core.state folder, so borg archives
#     it off-node;
#   - an exclude for the in-progress `*.part` file etcd writes while a snapshot
#     is being taken;
#   - a pre-backup check that the newest scheduled snapshot is recent, sane and
#     readable by etcdutl, before borg reads it;
#   - etcd-snapshot-backup.prom textfile metrics, so the cluster's alerts can
#     measure staleness per node (HOM-163 PR 2);
#   - I/O bandwidth caps on the snapshot read and the borg cache writes, because
#     ioprio has no effect on the NVMe `none` scheduler;
#   - the per-client retention override and the assertion that every fabricator
#     is enrolled in backup.clients.
#
# RKE2 nodes have no NixOS node_exporter (the cluster's DaemonSet runs there), so
# the check runs in the job's preHook rather than a clan preBackupScript: a
# failure in a preBackupScript (`+` ExecStartPre) would write no metrics.
{
  flake.nixosModules.etcd-snapshot-backup =
    {
      config,
      lib,
      pkgs,
      self,
      ...
    }:
    let
      snapdir = "/var/lib/rancher/rke2/server/db/snapshots";
      textfileDir = config.services.imperium.nodeExporter.textfileDirectory;
      promFile = "${textfileDir}/etcd-snapshot-backup.prom";
      host = config.networking.hostName;
      etcdutl = lib.getExe' pkgs.etcd "etcdutl";
    in
    {
      # A new fabricator (e.g. cerberus, later) must be enrolled, or its snapshots
      # would silently stop leaving the node once it joins the role.
      assertions = [
        {
          assertion = builtins.hasAttr host self.lib.backup.clients;
          message = "fabricator ${host}: every fabricator must be in backup.clients (modules/cartographa/_chart.nix) so its etcd snapshots are backed up off-node.";
        }
      ];

      # Enrols the job and adds the snapshots directory (clan-core's borgbackup
      # client role backs up the union of clan.core.state folders).
      clan.core.state.etcd-snapshots.folders = [ snapdir ];

      services.borgbackup.jobs.nas.exclude = [
        # etcd writes a snapshot to `*.part` and renames it; never archive a
        # half-written snapshot.
        "sh:${snapdir}/*.part"
      ];

      # Per-client retention (owner decision 2026-12-12): ~5 weeks, not #139's
      # 14d/8w/12m. A months-old etcd state is useless next to the PVs and Git.
      # mkOverride 40 beats _borgbackup-client.nix's mkForce (priority 50).
      services.borgbackup.jobs.nas.prune.keep = lib.mkOverride 40 {
        within = "2d";
        daily = 14;
        weekly = 4;
        monthly = 0;
      };

      systemd.services.borgbackup-job-nas.serviceConfig = {
        # ioprio has no effect on the NVMe `none` scheduler, so cap the bandwidth
        # the job may use on the snapshot device (read) and the cache disk (write).
        # The first run reads about 650 MB; the cap costs a few seconds per run.
        IOReadBandwidthMax = "${snapdir} 50M";
        IOWriteBandwidthMax = "/root/.cache/borg 50M";
      };

      services.borgbackup.jobs.nas.preHook = lib.mkAfter ''
        # Etcd snapshot pre-check (HOM-163): pick the newest scheduled snapshot,
        # require it is younger than 13 h and larger than 1 MiB, and that etcdutl
        # can read it. Runs after _borgbackup-client.nix's `trap 'exit 143'`.
        newest_epoch=$(find ${snapdir} -maxdepth 1 -type f -name "etcd-snapshot-${host}-[0-9]*" -printf '%f\n' \
          | sed -n 's/^etcd-snapshot-${host}-\([0-9][0-9]*\)$/\1/p' | sort -n | tail -1)
        if [ -z "$newest_epoch" ]; then
          echo "etcd snapshot pre-check: no scheduled snapshot in ${snapdir}" >&2
          exit 1
        fi
        newest_file="${snapdir}/etcd-snapshot-${host}-$newest_epoch"
        age=$(( $(date +%s) - newest_epoch ))
        if [ "$age" -gt $((13 * 3600)) ]; then
          echo "etcd snapshot pre-check: newest snapshot $newest_file is $((age / 3600)) h old (> 13 h)" >&2
          exit 1
        fi
        newest_size=$(stat -c %s "$newest_file")
        if [ "$newest_size" -le 1048576 ]; then
          echo "etcd snapshot pre-check: newest snapshot $newest_file is too small ($newest_size bytes)" >&2
          exit 1
        fi
        if ! ${etcdutl} snapshot status "$newest_file" >/dev/null 2>&1; then
          echo "etcd snapshot pre-check: ${etcdutl} snapshot status failed on $newest_file" >&2
          exit 1
        fi
        # Exposed for the postHook below.
        etcd_snapshot_newest_epoch=$newest_epoch
        etcd_snapshot_newest_size=$newest_size
      '';

      services.borgbackup.jobs.nas.postHook = lib.mkAfter ''
        # Only the last successful archive counts: keep the previous values after a
        # failed run, so a staleness alert measures from the last good archive.
        if [ "$exitStatus" -eq 0 ]; then
          {
            echo '# HELP etcd_snapshot_backup_newest_timestamp_seconds Filename epoch (seconds) of the newest scheduled etcd snapshot in the last successful archive.'
            echo '# TYPE etcd_snapshot_backup_newest_timestamp_seconds gauge'
            echo "etcd_snapshot_backup_newest_timestamp_seconds{node=\"${host}\"} ''${etcd_snapshot_newest_epoch:-0}"
            echo '# HELP etcd_snapshot_backup_newest_size_bytes Size in bytes of the newest scheduled etcd snapshot in the last successful archive.'
            echo '# TYPE etcd_snapshot_backup_newest_size_bytes gauge'
            echo "etcd_snapshot_backup_newest_size_bytes{node=\"${host}\"} ''${etcd_snapshot_newest_size:-0}"
          } > "${promFile}.tmp" && mv "${promFile}.tmp" "${promFile}" || echo "could not write ${promFile}" >&2
        fi
      '';
    };
}
