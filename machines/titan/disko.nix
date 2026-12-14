{ config, lib, ... }:
let
  # The sole NVMe in pve2: Crucial T500 2 TB, namespace WWN from its disk API.
  nvme = "/dev/disk/by-id/nvme-eui.000000000000000100a0752446535101";
  disks = config.hardware.facter.report.hardware.disk or [ ];
in
{
  boot.loader.grub = {
    enable = true;
    efiSupport = true;
    efiInstallAsRemovable = true;
    devices = [ "nodev" ];
  };

  disko.devices = {
    disk.titan = {
      # Toplevel uses partition labels and can build without facter.json.
      # Only generate a wipe script when the installer sees the pinned disk.
      device =
        if lib.any (disk: builtins.elem nvme (disk.unix_device_names or [ ])) disks then
          nvme
        else
          throw "titan: capture facter.json on the target and verify that it reports ${nvme} before running Disko";
      type = "disk";
      # Keep host partition labels distinct from the guest disk-main-* labels.
      content = {
        type = "gpt";
        partitions = {
          ESP = {
            size = "1G";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "umask=0077" ];
            };
          };
          root = {
            size = "100G";
            content = {
              type = "filesystem";
              format = "ext4";
              mountpoint = "/";
              mountOptions = [ "noatime" ];
            };
          };
          zfs = {
            size = "100%";
            content = {
              type = "zfs";
              pool = "tank";
            };
          };
        };
      };
    };

    zpool.tank = {
      type = "zpool";
      options = {
        ashift = "12";
        autotrim = "on";
      };
      rootFsOptions = {
        compression = "lz4";
        acltype = "posixacl";
        xattr = "sa";
        atime = "off";
        relatime = "on";
        dnodesize = "auto";
        normalization = "formD";
        mountpoint = "none";
        canmount = "off";
      };
      datasets.incus = {
        type = "zfs_fs";
        options.mountpoint = "none";
      };
    };
  };
}
