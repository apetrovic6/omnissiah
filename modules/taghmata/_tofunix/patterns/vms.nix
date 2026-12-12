# Proxmox virtual machines that a clan machine is installed onto.
#
#   manufactorum.vms.ryza = {
#     vmId = 120;
#     mac = "BC:24:11:5A:6E:01";
#     cores = 6;
#     memory = 16;
#     disk = 100;
#   };
#
# The VM boots the installer ISO (manufactorum.nix) only while its disk is
# empty: `scsi0` comes first in the boot order, so once
# `clan machines install` has written a bootloader the CD-ROM is never reached
# again and can stay attached.
#
# The disk is `scsi0` on virtio-scsi, so the guest sees it as
# /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi0, the id that clan's
# `ext4-single-disk` disko template (machines/mars/disko.nix) expects.
#
# `diskSpeed` becomes `scsi0`'s `speed` block (PVE `mbps_wr`, `iops_wr`, ...),
# and `extraDisks` attaches additional virtio-scsi drives (`scsi1`, `scsi2`, …)
# with their own `discard` and per-disk `speed` settings (QEMU throttles each
# block backend independently, never combined across disks). The provider
# re-sends only the drive's options, never its volume, and PVE applies throttle
# changes to a running VM live; discards and flushes pass unthrottled when
# `discard = "on"`. Null leaves `speed` out of the disk block, and PVE drops
# the throttle.
{
  config,
  lib,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.manufactorum;

  speedLimits = [
    "read"
    "readBurst"
    "write"
    "writeBurst"
    "iopsRead"
    "iopsReadBurst"
    "iopsWrite"
    "iopsWriteBurst"
  ];
  limit = mkOption {
    type = types.ints.unsigned;
    default = 0;
  };
  speedType = types.nullOr (
    types.submodule {
      options = lib.genAttrs speedLimits (_: limit);
    }
  );

  # The provider drops an all-zero `speed` block on read, so one would diff
  # forever; null is the way to say "no limits".
  checkZeroSpeed =
    path: speed:
    lib.throwIf (
      speed != null && lib.all (v: v == 0) (lib.attrValues speed)
    ) "${path}: every limit is 0; use null for no limits" speed;

  checkVm =
    name: vm:
    let
      interfaces = map (d: d.interface) vm.extraDisks;
      uniqueInterfaces = lib.unique interfaces;
      checkedRoot = checkZeroSpeed "manufactorum.vms.${name}.diskSpeed" vm.diskSpeed;
      checkedExtras = map (
        d: checkZeroSpeed "manufactorum.vms.${name}.extraDisks (${d.interface}).speed" d.speed
      ) vm.extraDisks;
    in
    builtins.seq checkedRoot (
      builtins.deepSeq checkedExtras (
        lib.throwIf (builtins.length interfaces != builtins.length uniqueInterfaces)
          "manufactorum.vms.${name}.extraDisks: duplicate SCSI interface in [${lib.concatStringsSep ", " interfaces}]"
          vm
      )
    );

  mkDisk =
    {
      interface,
      size,
      discard,
      speed,
      iothread ? true,
      ssd ? true,
      backup ? null,
    }:
    {
      datastore_id = cfg.datastore;
      inherit
        interface
        size
        discard
        iothread
        ssd
        ;
      file_format = "raw";
    }
    // lib.optionalAttrs (backup != null) { inherit backup; }
    // lib.optionalAttrs (speed != null) {
      speed = [
        {
          inherit (speed) read write;
          read_burstable = speed.readBurst;
          write_burstable = speed.writeBurst;
          iops_read = speed.iopsRead;
          iops_read_burstable = speed.iopsReadBurst;
          iops_write = speed.iopsWrite;
          iops_write_burstable = speed.iopsWriteBurst;
        }
      ];
    };
in
{
  options.manufactorum = {
    node = mkOption {
      type = types.str;
      description = "The Proxmox node the VMs run on.";
    };
    datastore = mkOption {
      type = types.str;
      description = "The datastore VM disks are created on.";
    };
    bridge = mkOption {
      type = types.str;
      description = "The bridge VM NICs attach to.";
    };
    installer = mkOption {
      type = types.str;
      description = "The CD-ROM file id the VMs install from, as an OpenTofu expression.";
    };

    vms = mkOption {
      default = { };
      description = "Virtual machines, by clan machine name.";
      type = types.attrsOf (
        types.submodule {
          options = {
            vmId = mkOption { type = types.ints.positive; };
            mac = mkOption {
              type = types.str;
              description = "Fixed, so the DHCP reservation survives a recreate.";
            };
            cores = mkOption { type = types.ints.positive; };
            memory = mkOption {
              type = types.ints.positive;
              description = "GiB.";
            };
            disk = mkOption {
              type = types.ints.positive;
              description = "GiB. Growing it is in place; shrinking it is refused.";
            };
            description = mkOption {
              type = types.str;
              default = "";
            };
            diskSpeed = mkOption {
              default = null;
              description = ''
                QEMU I/O limits on the disk, or null for none. MiB/s (PVE
                multiplies by 1024²) and operations per second, every request
                counting as one; 0 leaves that one unlimited, and at least one
                must be set. A burst rate drains a bucket of one second's burst
                (QEMU's default `*_max_length`), so 40/80 holds 80 for about
                2 s, then needs idle time to refill. Discards and flushes are
                never throttled.
              '';
              type = speedType;
            };
            extraDisks = mkOption {
              default = [ ];
              description = ''
                Additional virtio-scsi data disks attached alongside the root
                disk (`scsi0`). Each disk needs a distinct SCSI interface
                (`scsi1`..`scsi30`) and its own optional QEMU I/O limits; QEMU
                throttles per block backend, never combined across disks.
              '';
              type = types.listOf (
                types.submodule {
                  options = {
                    interface = mkOption {
                      type = types.strMatching "^scsi([1-9]|[12][0-9]|30)$";
                      description = "SCSI slot (`scsi1`..`scsi30`; `scsi0` is the root disk).";
                    };
                    size = mkOption {
                      type = types.ints.positive;
                      description = "GiB. Growing it is in place; shrinking it is refused.";
                    };
                    discard = mkOption {
                      type = types.enum [
                        "on"
                        "ignore"
                      ];
                      default = "ignore";
                      description = ''
                        Whether to pass guest TRIM/discard commands to the thin
                        pool (`"on"` or `"ignore"`). Defaults to `"ignore"` so
                        data volumes do not send unthrottled discard bursts.
                      '';
                    };
                    speed = mkOption {
                      default = null;
                      type = speedType;
                      description = "Per-disk QEMU I/O limits, or null for none.";
                    };
                    iothread = mkOption {
                      type = types.bool;
                      default = true;
                    };
                    ssd = mkOption {
                      type = types.bool;
                      default = true;
                    };
                    backup = mkOption {
                      type = types.nullOr types.bool;
                      default = null;
                      description = "Whether Proxmox vzdump includes this drive; null leaves the provider default (true).";
                    };
                  };
                }
              );
            };
          };
        }
      );
    };
  };

  config.resource.proxmox_virtual_environment_vm = lib.mapAttrs (name: vm: {
    inherit name;
    inherit (vm) description;
    node_name = cfg.node;
    vm_id = vm.vmId;
    tags = [
      "clan"
      "tofunix"
    ];

    machine = "q35";
    bios = "seabios";
    operating_system.type = "l26";
    on_boot = true;
    started = true;
    # The guest agent is enabled in the NixOS configuration; until it is
    # installed, the provider would wait for it on every apply.
    agent = {
      enabled = true;
      timeout = "2m";
    };

    # A virtual hardware watchdog (HOM-179): systemd in the guest pings it every
    # 30 s (stc/taghmata.nix RuntimeWatchdogSec), and a frozen guest is reset.
    # The Proxmox UI cannot add one; it only exists in the VM config.
    watchdog = {
      enabled = true;
      model = "i6300esb";
      action = "reset";
    };

    cpu = {
      inherit (vm) cores;
      type = "host";
    };
    memory.dedicated = vm.memory * 1024;

    scsi_hardware = "virtio-scsi-single";
    disk = [
      (mkDisk {
        interface = "scsi0";
        size = vm.disk;
        discard = "on";
        speed = vm.diskSpeed;
      })
    ]
    ++ map mkDisk vm.extraDisks;

    cdrom = {
      file_id = cfg.installer;
      interface = "ide2";
    };
    boot_order = [
      "scsi0"
      "ide2"
    ];

    # The provider declares this as a typed attribute, not a block, so in
    # JSON every field must be given. The zeros and "" are its "unset".
    network_device = [
      {
        inherit (cfg) bridge;
        model = "virtio";
        mac_address = vm.mac;
        disconnected = false;
        enabled = null; # deprecated; null keeps the attribute typed but unset
        firewall = false;
        mtu = 0;
        queues = 0;
        rate_limit = 0;
        trunks = "";
        vlan_id = 0;
      }
    ];

    serial_device = [ { device = "socket"; } ];

    # A destroy is a power-off, not a shutdown request the guest may ignore.
    stop_on_destroy = true;

    # Never let an apply power the VM off. The provider decides at apply time,
    # against the live PVE config, whether a change needs a restart (an `aio`
    # or `queues` mismatch on a disk, for one), and `tofu plan` cannot show
    # it. With this false such a change stays pending with a warning, and the
    # reboot is the operator's, outside CI hours. Changes the provider can
    # only make on a stopped VM fail the apply instead
    # (rebootAfterUpdateDisabledError): moving disks between datastores, TPM
    # changes, moving the cloud-init drive, converting to a template, and a
    # resize while restart-needing changes are pending.
    reboot_after_update = false;
  }) (lib.mapAttrs checkVm cfg.vms);
}
