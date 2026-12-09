# Dedicated observability data disks attached to lucius on pve2
# (modules/taghmata/_tofunix/manufactorum.nix, HOM-137):
#
#   scsi1 (60 GiB) -> /mnt/victoria-metrics  (VMSingle static local PV at .../data)
#   scsi2 (40 GiB) -> /mnt/victoria-logs     (VLSingle static local PV at .../data)
#
# Both drives have discard="ignore" in Proxmox and mount `nodiscard`, so neither
# online discard nor Sunday's `fstrim` sends unthrottled TRIMs into mars's etcd
# thin pool (`scsi0` still trims on Sun 04:30). `nofail` + a short device timeout
# keep lucius bootable before `tofunix apply` or if a data disk is absent.
#
# Preventing writes to the root filesystem when a mount is missing:
# - The mountpoint directories on root are 0555 root:root with no `data/` subdir.
# - `victoria-*-data-dir.service` only creates `<mount>/data` while the mount
#   unit is active (`BindsTo` + `ConditionPathIsMountPoint` + `AssertPathIsMountPoint`).
# - Kubernetes static `local` PVs point at `<mount>/data`, which kubelet refuses
#   to mount if it does not exist, so a missing disk can never spill onto `/`.
{ pkgs, ... }:
let
  disks = [
    {
      name = "victoria-metrics";
      interface = "scsi1";
      mountPoint = "/mnt/victoria-metrics";
      mountUnit = "mnt-victoria\\x2dmetrics.mount";
    }
    {
      name = "victoria-logs";
      interface = "scsi2";
      mountPoint = "/mnt/victoria-logs";
      mountUnit = "mnt-victoria\\x2dlogs.mount";
    }
  ];
in
{
  fileSystems = builtins.listToAttrs (
    map (d: {
      name = d.mountPoint;
      value = {
        device = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-${d.interface}";
        fsType = "ext4";
        # Format brand-new raw Proxmox disks once (systemd-makefs is a no-op if
        # libblkid sees any existing filesystem or partition table) and grow the
        # filesystem automatically if the disk is enlarged in manufactorum.nix.
        autoFormat = true;
        autoResize = true;
        options = [
          "noatime"
          "nodiscard"
          "errors=remount-ro"
          "nofail"
          "x-systemd.device-timeout=5s"
        ];
      };
    }) disks
  );

  # Empty read-only mountpoint stubs on root; never create `<mount>/data` here.
  systemd.tmpfiles.rules = map (d: "d ${d.mountPoint} 0555 root root -") disks;

  systemd.services = builtins.listToAttrs (
    map (d: {
      name = "${d.name}-data-dir";
      value = {
        description = "Prepare ${d.mountPoint}/data on the mounted ${d.name} disk";
        wantedBy = [ d.mountUnit ];
        bindsTo = [ d.mountUnit ];
        after = [ d.mountUnit ];
        before = [ "rke2-agent.service" ];
        unitConfig = {
          ConditionPathIsMountPoint = d.mountPoint;
          AssertPathIsMountPoint = d.mountPoint;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        path = [ pkgs.coreutils ];
        script = ''
          install -d -m 0755 ${d.mountPoint}/data
        '';
      };
    }) disks
  );
}
