# garage-backup's metadata snapshot off the node (HOM-251, docs/manual.md
# "Backups" and "Garage-backup metadata restore (HOM-251)"). Imported by the
# machines in cartographa `backup.garageMetadataHosts` (terra).
#
# garage-backup keeps its data blocks on the Synology but its SQLite metadata
# on local-path PVs (/mnt/storage/garage). Garage writes a metadata snapshot
# every 6-7.2 h into the PV (metadataAutoSnapshotInterval in
# modules/taghmata/nixidy/apps/datavault/garage-operator/_cluster-backup), and
# nothing else copies it anywhere. This adds to the HOM-24 borg job:
#   - a preHook that stages the newest complete snapshot plus the node's
#     identity files into a stable path (modules/rites/_garage-meta-stage.nix:
#     PV found by name, never by uid; skips a snapshot still being written;
#     age, size and quick_check);
#   - that path as a clan.core.state folder, so borg archives it to the NAS
#     and the Koofr sync takes it off-site;
#   - garage-metadata-backup.prom textfile metrics, for vm-backups'
#     GarageMetadata* alerts.
#
# Fail-soft, unlike the etcd pre-check (owner decision 2026-12-24): a failed
# check does not fail the job, which would also stop the etcd snapshots
# leaving the node. Borg archives the last good staged copy, and
# garage_metadata_backup_ok = 0 alerts on its own.
#
# The NixOS borg script runs under `set -e`; the hooks below guard every
# command so that nothing here can abort the job.
{
  flake.nixosModules.garage-metadata-backup =
    {
      config,
      lib,
      pkgs,
      self,
      ...
    }:
    let
      host = config.networking.hostName;
      stage = import ../../rites/_garage-meta-stage.nix { inherit pkgs; };
      # local-path's root for the `local-path` StorageClass (modules/stc/_taghmata.nix).
      storage = "/mnt/storage";
      root = "${storage}/garage";
      # local-path names a PV directory <pv>_<namespace>_<pvc>. Matches
      # metadata-garage-backup-<n> and metadata-garage-backup-storage-<n>-0,
      # not garage-main.
      pvInfix = "_garage-operator_metadata-garage-backup-";
      staging = "${storage}/garage-metadata-backup-staging";
      # Two snapshot intervals with Garage's jitter (2 x 6 h x 1.2): one missed
      # snapshot is tolerated.
      maxAge = toString (15 * 3600);
      textfileDir = config.services.imperium.nodeExporter.textfileDirectory;
      promFile = "${textfileDir}/garage-metadata-backup.prom";
      # Escaped: it goes inside the hooks' double-quoted echo strings.
      cluster = ''cluster=\"garage-backup\"'';
    in
    {
      assertions = [
        {
          assertion = builtins.elem host self.lib.backup.garageMetadataHosts;
          message = "${host} imports garage-metadata-backup but is not in backup.garageMetadataHosts (modules/cartographa/_chart.nix), so no alert watches it.";
        }
        {
          assertion = builtins.hasAttr host self.lib.backup.clients;
          message = "${host} imports garage-metadata-backup but is not in backup.clients (modules/cartographa/_chart.nix), so it has no borg job.";
        }
      ];

      clan.core.state.garage-backup-metadata.folders = [ staging ];

      systemd.tmpfiles.rules = [ "d ${staging} 0700 root root -" ];

      services.borgbackup.jobs.nas = {
        # A failed run's leftovers; the helper removes both itself.
        exclude = [
          "${staging}/incoming"
          "${staging}/previous"
        ];

        preHook = lib.mkAfter ''
          # Garage metadata staging (HOM-251), fail-soft: see
          # modules/taghmata/rke2/garage-metadata-backup.nix.
          garage_meta_ok=0
          if ${lib.getExe stage} ${root} ${pvInfix} ${staging} ${maxAge}; then
            garage_meta_ok=1
          else
            echo "garage metadata: staging failed; archiving the previous staged copy, if any" >&2
          fi
        '';

        postHook = lib.mkAfter ''
          # Only after a successful archive, so the timestamp is that of the
          # snapshot that actually left the node; kept as-is after a failure.
          if [ "$exitStatus" -eq 0 ]; then
            garage_meta_epoch=$(sed -n 's/^epoch=\([0-9][0-9]*\)$/\1/p' ${staging}/current/SNAPSHOT 2>/dev/null || true)
            garage_meta_size=$(sed -n 's/^size=\([0-9][0-9]*\)$/\1/p' ${staging}/current/SNAPSHOT 2>/dev/null || true)
            {
              echo '# HELP garage_metadata_backup_ok Whether the newest Garage metadata snapshot passed the staging check in the last successful borg run (0: an older staged copy was archived, or none).'
              echo '# TYPE garage_metadata_backup_ok gauge'
              echo "garage_metadata_backup_ok{${cluster}} ''${garage_meta_ok:-0}"
              if [ -n "$garage_meta_epoch" ] && [ -n "$garage_meta_size" ]; then
                echo '# HELP garage_metadata_backup_snapshot_timestamp_seconds Start time (from its name) of the Garage metadata snapshot in the last successful borg archive.'
                echo '# TYPE garage_metadata_backup_snapshot_timestamp_seconds gauge'
                echo "garage_metadata_backup_snapshot_timestamp_seconds{${cluster}} $garage_meta_epoch"
                echo '# HELP garage_metadata_backup_snapshot_size_bytes Size of the Garage metadata snapshot in the last successful borg archive.'
                echo '# TYPE garage_metadata_backup_snapshot_size_bytes gauge'
                echo "garage_metadata_backup_snapshot_size_bytes{${cluster}} $garage_meta_size"
              fi
            } > "${promFile}.tmp" && mv "${promFile}.tmp" "${promFile}" || echo "could not write ${promFile}" >&2
          fi
        '';
      };

      # As for the etcd snapshots: ioprio does nothing on NVMe's `none`
      # scheduler, so cap what the job reads from and writes to the storage
      # disk. Per run: copy (read + write), quick_check and borg's read of a
      # ~190 MB snapshot, about 11 s at the cap. Lists, so they add to
      # etcd-snapshot-backup.nix's caps on the other disk.
      systemd.services.borgbackup-job-nas.serviceConfig = {
        # Not the job's readWritePaths, which takes plain paths only: `-` lets
        # a missing directory (the storage disk not mounted) pass instead of
        # failing the unit with 226/NAMESPACE, which would stop the etcd
        # backup too. The helper then fails on it, and borg counts it in
        # borgbackup_missing_paths. Adds to nixpkgs' list.
        ReadWritePaths = [ "-${staging}" ];
        IOReadBandwidthMax = [ "${storage} 50M" ];
        IOWriteBandwidthMax = [ "${storage} 50M" ];
      };
    };
}
