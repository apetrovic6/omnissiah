# Manufactorum: the virtual machines on the Proxmox host at 192.168.1.11
# (the one mars runs on), and the installer they boot.
#
# A VM here is only the hardware. Installing NixOS onto it is still
# `clan machines install <name> --target-host root@<ip>` from the installer
# ISO; after that the machine is managed like any other clan machine.
{ config, ... }:
let
  # QEMU disk caps (MiB/s and ops/s). Start Lucius at A. mars (VM 100, an
  # etcd member) shares the `storage` thin pool with these VMs, and ryza's CI
  # pushed its WAL fsync p99 from <=8 ms to 16-32 ms on 2026-11-29 (HOM-50).
  # Write throughput correlated weakly with that (a 29 MB/s peak gave 16 ms,
  # so did 117); both 32 ms windows lined up with ryza discard bursts, which
  # QEMU throttling does not touch. So the first fix is the discard limit in
  # machines/ryza/discard.nix. Leave the caps off on ryza and stygies unless
  # the docs/manual.md runbook ("Disk limits on pve2") calls for them.
  ladder = {
    A = {
      write = 40;
      writeBurst = 80;
      iopsWrite = 400;
      iopsWriteBurst = 800;
      read = 150;
      iopsRead = 1500;
    };
    B = {
      write = 25;
      writeBurst = 50;
      iopsWrite = 250;
      iopsWriteBurst = 500;
      read = 100;
      iopsRead = 1000;
    };
    C = {
      write = 60;
      writeBurst = 120;
      iopsWrite = 600;
      iopsWriteBurst = 1200;
      read = 200;
      iopsRead = 2000;
    };
  };
in
{
  manufactorum = {
    # As mars (VM 100): disks on the `storage` thin pool, ISOs on the `iso`
    # NFS share.
    node = "pve2";
    datastore = "storage";
    bridge = "vmbr0";
    installer = "\${proxmox_download_file.nixos_installer.id}";

    vms.ryza = {
      description = "General-purpose clan machine. Managed by tofunix.";
      vmId = 120;
      # Proxmox's OUI, BC:24:11.
      mac = "BC:24:11:5A:6E:01";
      cores = 8;
      memory = import ./_ryza-memory.nix;
      disk = 350; # two std CI slots at 100 GiB overlay + 20 GiB /var each, plus the host
      diskSpeed = null; # ladder.A, only per the runbook
    };

    vms.stygies = {
      description = "Dev VM for Hermes and the user. Managed by tofunix.";
      vmId = 121;
      mac = "BC:24:11:5A:6E:02";
      cores = 6;
      memory = 16;
      disk = 250;
      diskSpeed = null; # ladder.A, only per the runbook
    };

    vms.lucius = {
      description = "Opt-in RKE2 worker. Managed by tofunix.";
      vmId = 122;
      mac = "BC:24:11:5A:6E:03";
      cores = 6;
      memory = 10;
      disk = 100;
      diskSpeed = ladder.A;
      # Dedicated data volumes for VictoriaMetrics (scsi1) and VictoriaLogs
      # (scsi2), sized above the 40 GiB / 20 GiB plan floors with headroom from
      # the 2 TB pve2 `storage` thin pool (HOM-137). `discard = "ignore"` drops
      # UNMAP requests in QEMU's block layer before they reach mars's etcd thin
      # pool; reserve the full 100 GiB allocation up front. `backup = false`
      # keeps Proxmox vzdump from duplicating 100 GiB of data volumes (metrics
      # use vmbackup to Garage; logs are excluded by plan). QEMU caps each drive
      # separately: 20 + 10 MiB/s on top of scsi0's 40 MiB/s ladder A puts
      # lucius's sustained write ceiling at 70 MiB/s (no write burst on the
      # data disks).
      extraDisks = [
        {
          interface = "scsi1";
          size = 60;
          discard = "ignore";
          backup = false;
          speed = {
            write = 20;
            iopsWrite = 200;
            read = 100;
            iopsRead = 1000;
          };
        }
        {
          interface = "scsi2";
          size = 40;
          discard = "ignore";
          backup = false;
          speed = {
            write = 10;
            iopsWrite = 100;
            read = 50;
            iopsRead = 500;
          };
        }
      ];
    };
  };

  # A pinned release with its checksum, never `latest-…`: the latter changes
  # size on every channel bump, and the provider would download it again.
  resource.proxmox_download_file.nixos_installer = {
    node_name = config.manufactorum.node;
    datastore_id = "iso";
    content_type = "iso";
    url = "https://releases.nixos.org/nixos/26.05/nixos-26.05.14979.94c3211b0ee8/nixos-minimal-26.05.14979.94c3211b0ee8-x86_64-linux.iso";
    checksum = "54034d71971b8937c8e5d85c252053be1a4e010d613d197ba3587dca7548618e";
    checksum_algorithm = "sha256";
    overwrite = false;
  };
}
