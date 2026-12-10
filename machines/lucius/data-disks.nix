# Dedicated observability data disks attached to lucius on pve2
# (modules/taghmata/_tofunix/manufactorum.nix, HOM-137):
#
#   scsi1 (60 GiB) -> /mnt/victoria-metrics  (VMSingle static local PV at .../data)
#   scsi2 (40 GiB) -> /mnt/victoria-logs     (VLSingle static local PV at .../data)
#
# Discard handling:
# - QEMU `scsi-hd` still advertises UNMAP to the guest, while Proxmox's
#   `discard = "ignore"` drops discard requests in QEMU's block layer before
#   they reach mars's etcd thin pool.
# - Mounting with `nodiscard` and `X-fstrim.notrim` keeps online discard off
#   and makes Sunday's `fstrim --listed-in /etc/fstab` skip both data drives
#   explicitly (`scsi0` still trims on Sun 04:30).
#
# Safe one-time formatting & boot safety:
# - `nofail` removes `Before=local-fs.target` so lucius boots cleanly if a data
#   disk is not yet attached, while keeping systemd's default 90 s device wait
#   so a slow boot under pve2 CI load does not silently miss mounting a disk.
# - Instead of `autoFormat` (`x-systemd.makefs`, which would reformat any disk
#   whose primary superblock became unreadable), a mount-ordered one-shot unit
#   formats a device ONLY when `blkid -p` finds no signature AND the entire
#   first 1 MiB is all zero bytes (fresh Proxmox thin volume). Any non-zero
#   unrecognized disk is refused so `e2fsck -b <backup superblock>` recovery
#   remains intact.
#
# Preventing writes to the root filesystem when a mount is missing:
# - The mountpoint directories on root are 0555 root:root with no `data/` subdir.
# - `victoria-*-data-dir.service` creates `<mount>/data` with `mkdir -p` (never
#   resetting existing ownership or kubelet fsGroup 2775 permissions) only while
#   the mount unit is active (`BindsTo` + `ConditionPathIsMountPoint` +
#   `AssertPathIsMountPoint`).
# - Kubernetes static `local` PVs point at `<mount>/data`, which kubelet refuses
#   to mount if it does not exist, so a missing disk can never spill onto `/`.
{ pkgs, ... }:
let
  disks = [
    {
      name = "victoria-metrics";
      label = "vm-metrics";
      interface = "scsi1";
      mountPoint = "/mnt/victoria-metrics";
      mountUnit = "mnt-victoria\\x2dmetrics.mount";
      deviceEscaped = "dev-disk-by\\x2did-scsi\\x2d0QEMU_QEMU_HARDDISK_drive\\x2dscsi1";
    }
    {
      name = "victoria-logs";
      label = "vl-logs";
      interface = "scsi2";
      mountPoint = "/mnt/victoria-logs";
      mountUnit = "mnt-victoria\\x2dlogs.mount";
      deviceEscaped = "dev-disk-by\\x2did-scsi\\x2d0QEMU_QEMU_HARDDISK_drive\\x2dscsi2";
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
        # Grow ext4 automatically if the disk is later enlarged in manufactorum.nix.
        autoResize = true;
        options = [
          "noatime"
          "nodiscard"
          "errors=remount-ro"
          "nofail"
          "X-fstrim.notrim"
          "x-systemd.requires=${d.name}-format-if-blank.service"
        ];
      };
    }) disks
  );

  # Empty read-only mountpoint stubs on root; never create `<mount>/data` here.
  systemd.tmpfiles.rules = map (d: "d ${d.mountPoint} 0555 root root -") disks;

  systemd.services = builtins.listToAttrs (
    builtins.concatMap (d: [
      {
        name = "${d.name}-format-if-blank";
        value = {
          description = "Format ${d.interface} for ${d.name} only if completely blank";
          # Run in early boot before systemd-fsck@ and the mount unit, matching
          # systemd-makefs@. Never restart on nixos-rebuild switch (which would
          # propagate through the mount unit's Requires= and try to unmount live
          # TSDB storage whenever e2fsprogs/util-linux updates).
          restartIfChanged = false;
          bindsTo = [ "${d.deviceEscaped}.device" ];
          after = [
            "${d.deviceEscaped}.device"
            "local-fs-pre.target"
          ];
          before = [
            "systemd-fsck@${d.deviceEscaped}.service"
            d.mountUnit
            "shutdown.target"
          ];
          conflicts = [ "shutdown.target" ];
          unitConfig = {
            DefaultDependencies = false;
            IgnoreOnIsolate = true;
          };
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          path = [
            pkgs.diffutils
            pkgs.e2fsprogs
            pkgs.util-linux
          ];
          script = ''
            set -euo pipefail
            dev=/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-${d.interface}
            if [ ! -b "$dev" ]; then
              echo "${d.name}-format-if-blank: block device $dev not present" >&2
              exit 1
            fi

            rc=0
            blkid -p "$dev" >/dev/null 2>&1 || rc=$?
            if [ "$rc" -eq 0 ]; then
              echo "${d.name}-format-if-blank: $dev already has a filesystem or partition signature; skipping format"
              exit 0
            fi
            if [ "$rc" -ne 2 ]; then
              echo "${d.name}-format-if-blank: blkid probe of $dev failed with exit $rc; refusing to format" >&2
              exit 1
            fi

            # blkid exit 2 means no signature found. Require the entire first
            # 1 MiB to be zero bytes so a damaged superblock on an existing
            # filesystem can never be overwritten (recover with e2fsck -b).
            if ! cmp -s -n 1048576 "$dev" /dev/zero; then
              echo "${d.name}-format-if-blank: REFUSING to format $dev — no blkid signature, but first 1 MiB is non-zero (possible superblock corruption; inspect with e2fsck -b)" >&2
              exit 1
            fi

            echo "${d.name}-format-if-blank: $dev is unformatted with all-zero first 1 MiB; creating ext4 (${d.label})"
            mkfs.ext4 -E nodiscard -L ${d.label} "$dev"
          '';
        };
      }
      {
        name = "${d.name}-data-dir";
        value = {
          description = "Ensure ${d.mountPoint}/data exists on the mounted ${d.name} disk";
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
          # Use mkdir -p rather than install -d -m so existing group ownership
          # and 2775 fsGroup permissions set by kubelet are never stripped.
          script = ''
            mkdir -p ${d.mountPoint}/data
          '';
        };
      }
    ]) disks
  );
}
