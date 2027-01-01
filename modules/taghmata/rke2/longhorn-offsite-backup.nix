# The cluster apps' files off-site (docs/manual.md "App volumes off-site").
# Imported by the machine in cartographa `backup.longhornOffsite.host` (terra).
#
# Longhorn backs every volume up nightly to an NFS share on the NAS (recurring
# job `backup-daily`, 02:00 UTC), which is the only copy outside the cluster.
# This adds the chosen volumes to the HOM-24 borg job, whose repository the Koofr
# sync takes off-site:
#   - a pre-backup step copies their backup directories from the share to a
#     stable path (modules/rites/_longhorn-offsite-stage.nix);
#   - that path is a clan.core.state folder;
#   - longhorn-offsite-backup.prom carries the metrics for vm-backups'
#     LonghornOffsite* alerts.
#
# Fail-soft, as the Garage metadata step: a NAS or Longhorn problem must not stop
# the etcd snapshots leaving the node. borg then archives the last good copy, and
# the timestamps stop moving, which alerts.
{
  flake.nixosModules.longhorn-offsite-backup =
    {
      config,
      lib,
      pkgs,
      self,
      ...
    }:
    let
      host = config.networking.hostName;
      inherit (self.lib.backup) longhornOffsite;
      stage = import ../../rites/_longhorn-offsite-stage.nix { inherit pkgs; };
      mountPoint = "/mnt/longhorn-backup";
      staging = "/mnt/storage/longhorn-offsite-backup-staging";
      lists = pkgs.writeText "longhorn-offsite.json" (
        builtins.toJSON { inherit (longhornOffsite) include skip; }
      );
      textfileDir = config.services.imperium.nodeExporter.textfileDirectory;
      promFile = "${textfileDir}/longhorn-offsite-backup.prom";
    in
    {
      assertions = [
        {
          assertion = host == longhornOffsite.host;
          message = "${host} imports longhorn-offsite-backup but backup.longhornOffsite.host is ${longhornOffsite.host} (modules/cartographa/_chart.nix), so no alert watches it.";
        }
        {
          assertion = builtins.hasAttr host self.lib.backup.clients;
          message = "${host} imports longhorn-offsite-backup but is not in backup.clients (modules/cartographa/_chart.nix), so it has no borg job.";
        }
      ];

      # Read-only, mounted only while the step reads it. `soft`: a dead NAS gives
      # an error, not a hung backup job.
      fileSystems.${mountPoint} = {
        device = longhornOffsite.source;
        fsType = "nfs";
        options = [
          "ro"
          "nfsvers=3"
          "nolock"
          "soft"
          "timeo=100"
          "noauto"
          "nofail"
          "x-systemd.automount"
          "x-systemd.idle-timeout=10min"
          "x-systemd.mount-timeout=30s"
        ];
      };

      systemd.tmpfiles.rules = [ "d ${staging} 0700 root root -" ];

      clan.core.state.longhorn-offsite = {
        folders = [ staging ];
        # Outside the job's sandbox, so it can trigger the automount and write the
        # staging directory. All pre-backup steps share 30 minutes. A trial on terra
        # (2027-01-01, 534 MB) took 44 s for the first copy and 5 s for the next.
        preBackupScript = ''
          ${pkgs.coreutils}/bin/timeout -k 30 15m ${lib.getExe stage} ${mountPoint} ${staging} ${lists} \
            || echo "longhorn off-site: staging failed; archiving the previous copies" >&2
        '';
      };

      services.borgbackup.jobs.nas.postHook = lib.mkAfter ''
        # Only after a successful archive, so the timestamps are those of the
        # backups that actually left the node.
        if [ "$exitStatus" -eq 0 ] && [ -f ${staging}/metrics.prom ]; then
          install -m 0644 ${staging}/metrics.prom "${promFile}.tmp" && mv "${promFile}.tmp" "${promFile}" \
            || echo "could not write ${promFile}" >&2
        fi
      '';

      systemd.services.borgbackup-job-nas.serviceConfig = {
        IOReadBandwidthMax = [ "/mnt/storage 50M" ];
        IOWriteBandwidthMax = [ "/mnt/storage 50M" ];
      };
    };
}
