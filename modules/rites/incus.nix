{ ... }:
{
  flake.nixosModules.incus-hypervisor =
    {
      config,
      lib,
      pkgs,
      utils,
      ...
    }:
    let
      inherit (lib) mkOption types;
      cfg = config.services.imperium.incus;
      exporter = config.services.imperium.nodeExporter or { };
      textfileDir = exporter.textfileDirectory or "/var/lib/node-exporter-textfile";
      text =
        description: default:
        mkOption {
          inherit description default;
          type = types.str;
        };
      bool =
        description: default:
        mkOption {
          inherit description default;
          type = types.bool;
        };
      unsigned =
        description: default:
        mkOption {
          inherit description default;
          type = types.ints.unsigned;
        };
      size =
        description:
        mkOption {
          inherit description;
          type = types.strMatching "[1-9][0-9]*(MiB|GiB)";
        };
      dimensions = [
        "readMib"
        "writeMib"
        "readIops"
        "writeIops"
      ];
      burstKey = base: builtins.replaceStrings [ "Mib" "Iops" ] [ "BurstMib" "BurstIops" ] base;
      ioKeys = dimensions ++ map burstKey dimensions;
      diskOptions = { name, ... }: {
        options = {
          size = size "Capacity in MiB or GiB. Only increases are applied after creation.";
          pool = text "Incus storage pool. Set at creation; drift-only thereafter." "default";
          volume = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Custom block volume name, defaulting to `<instance>-<disk>`. Must be null for root.";
          };
          bootPriority = mkOption {
            type = types.nullOr types.ints.unsigned;
            default = if name == "root" then 10 else null;
            description = "Disk boot priority. Set at creation; drift-only thereafter.";
          };
          zfsReserveSpace = bool "Reserve space on the custom ZFS volume at creation." false;
          zfsBlocksize = mkOption {
            type = types.nullOr (
              types.enum [
                "4KiB"
                "8KiB"
                "16KiB"
                "32KiB"
                "64KiB"
                "128KiB"
              ]
            );
            default = null;
            description = "Custom ZFS volume block size at creation; null uses the pool default.";
          };
          ioLimits = mkOption {
            default = null;
            type = types.nullOr (
              types.submodule {
                options = lib.genAttrs ioKeys (_: unsigned "Per-disk I/O limit; 0 leaves this dimension unset." 0);
              }
            );
            description = "Per-disk sustained and burst throughput (MiB/s) and IOPS limits. Reconciled in place; null removes the managed limits.";
          };
        };
      };
      macType = types.strMatching "([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}";
      instanceOptions = {
        options = {
          type = mkOption {
            type = types.enum [
              "vm"
              "container"
            ];
            default = "vm";
            description = "Instance type. Set at creation; drift-only thereafter.";
          };
          description = text "Incus instance description set at creation." "";
          profiles = mkOption {
            type = types.listOf types.str;
            default = [ "default" ];
            description = "Profiles applied at creation; drift-only thereafter.";
          };
          cpu = mkOption {
            type = types.ints.between 1 2147483647;
            description = "CPU count (`limits.cpu`). Reconciled while stopped.";
          };
          memory = size "RAM allocation (`limits.memory`). Reconciled while stopped.";
          mac = mkOption {
            type = macType;
            description = "MAC pinned on eth0. Set at creation; drift-only thereafter.";
          };
          bridge = text "Host bridge for eth0. Set at creation; drift-only thereafter." "br0";
          extraNics = mkOption {
            type = types.attrsOf (
              types.submodule {
                options = {
                  mac = mkOption {
                    type = macType;
                    description = "Pinned MAC for this NIC.";
                  };
                  bridge = text "Host bridge for this NIC." "br0";
                };
              }
            );
            default = { };
            description = "Additional bridged NICs keyed by Incus device name. Set at creation; drift-only thereafter.";
          };
          secureboot = bool "Use UEFI Secure Boot (VMs only). Set at creation; drift-only thereafter." false;
          nesting = bool "Enable Incus security.nesting. Set at creation; drift-only thereafter." false;
          watchdog = bool "Attach an Intel i6300esb watchdog with reset action (VMs only). Set at creation; drift-only thereafter." false;
          autostart = {
            enable = bool "Autostart on Incus host boot. Set at creation; drift-only thereafter." true;
            priority = unsigned "Autostart priority (higher boots first). Set at creation; drift-only thereafter." 50;
            delay = unsigned "Autostart delay in seconds. Set at creation; drift-only thereafter." 0;
          };
          rawConfig = mkOption {
            type = types.attrsOf types.str;
            default = { };
            description = "Extra Incus configuration set at creation; drift-only thereafter. Cannot override first-class options.";
          };
          disks = mkOption {
            type = types.attrsOf (types.submodule diskOptions);
            description = ''
              Disk devices, including root. Names are limited to 15 lowercase
              ASCII alphanumerics starting with a letter to keep the `incus_<name>`
              serial short. Non-root disks are custom VM block volumes.
              After creation only I/O limits and increases in size are applied.
            '';
          };
        };
      };
      allDisks = lib.concatLists (
        lib.mapAttrsToList (
          instance: v: lib.mapAttrsToList (device: disk: { inherit instance device disk; }) v.disks
        ) cfg.instances
      );
      macs = lib.concatMap (
        vm: map lib.toLower ([ vm.mac ] ++ lib.mapAttrsToList (_: nic: nic.mac) vm.extraNics)
      ) (builtins.attrValues cfg.instances);
      customVolumes = map (
        {
          instance,
          device,
          disk,
        }:
        [
          disk.pool
          (if disk.volume == null then "${instance}-${device}" else disk.volume)
        ]
      ) (builtins.filter (d: d.device != "root") allDisks);
      noDuplicates = xs: builtins.length xs == builtins.length (lib.unique xs);
      reserved = [
        "user.managed-by"
        "limits.cpu"
        "limits.memory"
        "security.secureboot"
        "security.nesting"
      ];
      spec = pkgs.writeText "incus-reconcile.json" (builtins.toJSON { inherit (cfg) instances; });
    in
    {
      options.services.imperium.incus = {
        enable = lib.mkEnableOption "conservative declarative Incus reconciliation";
        package = mkOption {
          type = types.package;
          default = pkgs.callPackage ./incus/_package.nix { };
          defaultText = lib.literalExpression "pkgs.callPackage ./incus/_package.nix { }";
          description = "The incus-reconcile package.";
        };
        socketPath = mkOption {
          type = types.strMatching "/.+";
          default = "/var/lib/incus/unix.socket";
          description = "Absolute path to the local Incus administrative Unix socket.";
        };
        interval = text "Systemd timer's OnUnitActiveSec interval for reconciliation." "5min";
        instances = mkOption {
          type = types.attrsOf (types.submodule instanceOptions);
          default = { };
          description = ''
            Declarative instances owned by `user.managed-by=nix`. Missing
            instances are created stopped. Only CPU, RAM, disk I/O limits and
            disk growth are reconciled on existing owned instances. Other
            discrepancies are reported as drift. Nothing is deleted.
          '';
        };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = config.virtualisation.incus.enable && config.virtualisation.incus.preseed != null;
            message = "services.imperium.incus requires virtualisation.incus with preseed configured.";
          }
          {
            assertion = noDuplicates macs;
            message = "services.imperium.incus instances must have unique MAC addresses.";
          }
          {
            assertion = noDuplicates customVolumes;
            message = "services.imperium.incus custom volume (pool, name) pairs must be unique.";
          }
        ]
        ++ lib.concatLists (
          lib.mapAttrsToList (name: vm: [
            {
              assertion =
                vm.disks ? root
                && vm.disks.root.volume == null
                && !vm.disks.root.zfsReserveSpace
                && vm.disks.root.zfsBlocksize == null;
              message = "Incus instance ${name} needs a root disk without custom volume options.";
            }
            {
              assertion =
                vm.type == "vm" || (!vm.watchdog && !vm.secureboot && builtins.attrNames vm.disks == [ "root" ]);
              message = "Incus instance ${name}: watchdog, Secure Boot and custom block volumes require a VM.";
            }
            {
              assertion = lib.all (
                device: !(builtins.hasAttr device vm.disks) && builtins.match "eth[1-9][0-9]*" device != null
              ) (builtins.attrNames vm.extraNics);
              message = "Incus instance ${name}: extra NIC names must be eth1 or higher and not collide with disks.";
            }
            {
              assertion = lib.all (
                key:
                !(
                  lib.elem key reserved
                  || lib.hasPrefix "boot.autostart" key
                  || (
                    vm.watchdog
                    && lib.elem key [
                      "raw.qemu"
                      "raw.qemu.conf"
                    ]
                  )
                )
              ) (builtins.attrNames vm.rawConfig);
              message = "Incus instance ${name}: rawConfig overrides a first-class option.";
            }
          ]) cfg.instances
        )
        ++ lib.concatMap (
          {
            instance,
            device,
            disk,
          }:
          [
            {
              assertion = device != "eth0" && builtins.match "[a-z][a-z0-9]{0,14}" device != null;
              message = "Incus instance ${instance}: invalid disk device name ${device}.";
            }
            {
              assertion =
                disk.ioLimits == null
                || (
                  lib.any (key: disk.ioLimits.${key} != 0) dimensions
                  && lib.all (
                    key:
                    let
                      base = disk.ioLimits.${key};
                      burst = disk.ioLimits.${burstKey key};
                    in
                    burst == 0 || (base > 0 && burst >= base)
                  ) dimensions
                );
              message = "Incus instance ${instance} disk ${device}: I/O limits must be nonzero and the burst cannot be below its base limit.";
            }
          ]
        ) allDisks;

        systemd.tmpfiles.rules = lib.optional (
          !(exporter.enable or false)
        ) "d ${textfileDir} 0755 root root -";
        systemd.services.incus-reconcile = {
          description = "Reconcile declarative Incus instances";
          wantedBy = [ "multi-user.target" ];
          after = [
            "incus.service"
            "incus-preseed.service"
            "systemd-tmpfiles-setup.service"
          ];
          requires = [
            "incus.service"
            "incus-preseed.service"
          ];
          # At boot, apply pending limits while the VMs are still stopped,
          # before Incus autostarts them. docs/manual.md "Incus CPU and memory changes".
          before = [ "incus-startup.service" ];
          restartTriggers = [
            spec
            cfg.package
          ];
          serviceConfig = {
            Type = "oneshot";
            TimeoutStartSec = "5min";
            PrivateNetwork = true;
            RestrictAddressFamilies = [ "AF_UNIX" ];
            ExecStart = utils.escapeSystemdExecArgs [
              (lib.getExe cfg.package)
              "-spec"
              spec
              "-socket"
              cfg.socketPath
              "-lock"
              "/run/incus-reconcile.lock"
              "-metrics-file"
              "${textfileDir}/incus-reconcile.prom"
            ];
          };
        };
        # The oneshot is normally inactive, so restartTriggers alone doesn't
        # start it on switch. Queue it after daemon-reload, not with the old spec.
        system.activationScripts.incus-reconcile-trigger = lib.stringAfter [ "etc" ] ''
          if [ -d /run/systemd/system ] && /run/current-system/sw/bin/systemctl is-active --quiet incus-preseed.service 2>/dev/null; then
            echo incus-reconcile.service >> /run/nixos/activation-restart-list
          fi
        '';
        systemd.timers.incus-reconcile = {
          description = "Check declarative Incus instances periodically";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "2min";
            OnUnitActiveSec = cfg.interval;
            RandomizedDelaySec = "15s";
          };
        };
      };
    };

  perSystem =
    {
      lib,
      pkgs,
      system,
      ...
    }:
    lib.mkIf (system == "x86_64-linux") {
      packages.incus-reconcile = pkgs.callPackage ./incus/_package.nix { };
    };
}
