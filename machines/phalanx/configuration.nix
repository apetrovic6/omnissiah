{
  self,
  lib,
  config,
  pkgs,
  ...
}:
let
  diskId = "/dev/disk/by-id/nvme-WD_BLACK_SN770_2TB_23462Z801872";
  # Derive the slot name and pause path from _ci-slots.nix (single source of
  # truth even while phalanx.slotsEnabled is gated off).
  phalanxSlotDef =
    (import ../../modules/rites/_ci-slots.nix {
      phalanx = {
        slotsEnabled = true;
        trustedEgress = true;
      };
    }).hosts.phalanx;
  ciSlotName = builtins.head (builtins.attrNames phalanxSlotDef.slots);
  ciPauseFile = phalanxSlotDef.pauseFile;
  ciPauseDir = builtins.dirOf ciPauseFile;
in
{
  imports = [
    self.nixosModules.workstation-host
    # self.inputs.magos.nixosModules
    self.inputs.nixos-hardware.nixosModules.common-cpu-amd
    self.inputs.nixos-hardware.nixosModules.common-gpu-nvidia
    self.nixosModules.proaudio
    self.inputs.nixvirt.nixosModules.default

    # Extra drives (HOM-210): /data is the old Windows NVMe, /games a SATA SSD,
    # /bulk a hard drive.
    (import ../../modules/rites/_data-disk.nix {
      device = "/dev/disk/by-id/nvme-ADATA_SX8200PNP_2L162LCNC4J2";
      serial = "2L162LCNC4J2";
      user = "apetrovic";
      folders = [
        "games"
        "models"
      ];
      rootFolders = [
        "vm"
        "ci"
      ];
      # Caches: the root disk is reset at every boot.
      homeFolders = {
        ".cache/go-build" = "cache/go-build";
        ".cache/nix" = "cache/nix";
        ".cargo" = "cache/cargo";
        ".gradle" = "cache/gradle";
        "go" = "cache/go";
      };
    })
    (import ../../modules/rites/_data-disk.nix {
      name = "games";
      device = "/dev/disk/by-id/ata-CT2000BX500SSD1_2407E8986CC9";
      serial = "2407E8986CC9";
      user = "apetrovic";
      folders = [ "steam" ];
    })
    (import ../../modules/rites/_data-disk.nix {
      name = "bulk";
      device = "/dev/disk/by-id/ata-ST2000DM008-2FR102_WFL3XC6P";
      serial = "WFL3XC6P";
      user = "apetrovic";
      folders = [
        "archive"
        "games"
        "models"
      ];
      parkHeads = false;
    })
    (import ../../modules/rites/_windows-vm.nix {
      dir = "/data/vm";
      user = "apetrovic";
    })
    # Same paths as before, stored on /data. Without the drive nothing is mounted.
    {
      fileSystems =
        lib.mapAttrs
          (_: device: {
            inherit device;
            fsType = "none";
            options = [
              "bind"
              "nofail"
            ];
          })
          {
            "/home/apetrovic/Games" = "/data/games/Games";
            "/home/apetrovic/.local/share/Steam/steamapps" = "/data/games/steamapps";
            # The CI slot's disk images (gated off in modules/rites/_ci-slots.nix).
            ${config.microvm.stateDir} = "/data/ci";
          };
    }

    ./vllm.nix

    # Strata's models (Qwen4, Inkling 2 Mini, Hy4-Flash) are llama-swap entries
    # on :8001 (./strata.nix registers them). ./llama-cpp.nix stays unimported.
    ./strata.nix
    ./llama-swap.nix
  ];

  # 2x RTX 3080 (Ampere, 8.6): the cuda-packages set llama.cpp and Strata come
  # from (modules/rites/cuda.nix). Built in that flake's CI, never here.
  services.imperium.cuda.arch = "sm86";

  # Lets phalanx build the aarch64 closure for servitor (Banana Pi BPI-M5)
  # without a native aarch64 builder. The signed U-Boot is unaffected -- it is
  # pinned to an x86_64 build platform and cross-compiles, because the Amlogic
  # signing tool is an x86_64 binary and its Makefile dispatches on `uname -m`.
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  nixpkgs.config = {
    allowUnfreePredicate =
      pkg:
      builtins.elem (lib.getName pkg) [
        "replace"
        "nvidia"
      ];
    permittedInsecurePackages = [
      "electron-39.8.10"
      "pnpm-10.29.2"
    ];
  };

  programs.kdeconnect.enable = true;

  magos.niri.outputs = {
    "DP-2" = {
      scale = 1.33;
      mode = "3840x2160@119.999";
    };
  };

  networking.interfaces.enp6s0 = {
    useDHCP = false;
    ipv4.addresses = [
      {
        address = self.lib.hosts.phalanx.ip;
        prefixLength = 24;
      }
    ];
  };

  networking = {
    nameservers = self.lib.lan.resolvers;
    defaultGateway = {
      address = self.lib.lan.gateway;
      interface = "enp6s0";
    };
  };

  virtualisation.waydroid.enable = true;

  # Use NixOS's iptables-nft firewall (firewall.service) rather than native
  # nftables.service: nftables.service runs `flush ruleset` on reload, which
  # wipes the ephemeral CI slot firewall chains (forgejo-runner-ephemeral.nix).
  # networking.nftables.enable stays off.

  # Copy-on-write fragments microVM images badly on btrfs, so mark
  # /var/lib/microvms NOCOW (it sits directly on the persistent subvol=lib
  # subvolume, no impermanence bind-mount needed). Also ensure the runtime pause
  # directory exists for `ci-slot` even while the slot is gated off.
  systemd.tmpfiles.rules = [
    "h /var/lib/microvms - - - - +C"
  ]
  ++ lib.optional (
    !config.services.imperium.forgejoEphemeral.enable
  ) "d ${ciPauseDir} 0770 root wheel - -";

  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "ci-slot";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.systemd
      ];
      text = ''
        pause_dir=${lib.escapeShellArg ciPauseDir}
        pause_file=${lib.escapeShellArg ciPauseFile}
        slot_name=${lib.escapeShellArg ciSlotName}
        vm_unit="microvm@$slot_name.service"
        inhibit_unit="forgejo-ephemeral-sleep-inhibit@$slot_name.service"

        vm_state() {
          local load active sub
          load=$(systemctl show -P LoadState "$vm_unit" 2>/dev/null || echo not-found)
          if [[ "$load" != loaded ]]; then
            echo "not-configured"
            return
          fi
          active=$(systemctl show -P ActiveState "$vm_unit" 2>/dev/null || echo unknown)
          sub=$(systemctl show -P SubState "$vm_unit" 2>/dev/null || echo unknown)
          echo "$active ($sub)"
        }

        case "''${1:-}" in
          pause)
            if [[ ! -d "$pause_dir" ]]; then
              echo "ci-slot: $pause_dir is missing (run systemd-tmpfiles --create)" >&2
              exit 1
            fi
            umask 007
            : > "$pause_file"
            state=$(vm_state)
            if [[ "$state" == active* || "$state" == activating* ]]; then
              echo "Paused new CI claims; active job in $slot_name ($state) will finish cleanly."
            else
              echo "Paused new CI claims for $slot_name (vm: $state)."
            fi
            ;;
          resume)
            rm -f "$pause_file"
            echo "Resumed CI claims for $slot_name (vm: $(vm_state))."
            ;;
          status)
            if [[ ! -d "$pause_dir" ]]; then
              echo "claims:  paused ($pause_dir missing; slotctl fails closed)"
            elif [[ -e "$pause_file" || -L "$pause_file" ]]; then
              echo "claims:  paused ($pause_file present)"
            else
              echo "claims:  accepting"
            fi
            echo "vm:      $(vm_state)"
            inhibit=$(systemctl show -P ActiveState "$inhibit_unit" 2>/dev/null || echo inactive)
            echo "inhibit: $inhibit"
            ;;
          *)
            echo "usage: ci-slot <pause|resume|status>" >&2
            exit 2
            ;;
        esac
      '';
    })
  ];

  boot = {
    kernelParams = [ "amd_iommu=on" ];
    kernelModules = [
      "kvm-amd"
      "vfio-pci"
      "r8169"
    ];
  };

  programs.virt-manager.enable = true;
  users.groups.libvirtd.members = [ "apetrovic" ];
  virtualisation.libvirtd.enable = true;
  virtualisation.spiceUSBRedirection.enable = true;
  services.qemuGuest.enable = true;
  services.spice-vdagentd.enable = true;

  # Let libvirt’s qemu use the bridge
  virtualisation.libvirtd = {
    allowedBridges = [ "virbr0" ];
  };

  hardware.nvidia.prime.sync.enable = lib.mkForce false;
  hardware.nvidia.prime.offload.enable = lib.mkForce false;

  # Realtime groundwork already comes from the rocksmith module via the
  # "gaming" tag; this adds the plugin search paths, JACK, a buffer ceiling
  # for mixdown sessions, and the DAW/plugin set.
  # Trying regreet; "tuigreet" (the default) switches back.
  services.imperium.greeter = "regreet";

  services.imperium.proaudio = {
    enable = true;
    soundcraft.enable = true;
    yabridge.enable = true;
    nam.enable = true;
    ilok.enable = true;
  };

  boot = {
    # llama-swap's models total ~80GB of mmap'ed weights, and MoE decode
    # reads experts straight out of the page cache, token by token. The
    # default swappiness (60) evicts exactly those pages first when a
    # build or a browser pressures memory -- zram had 23.5GB of them in
    # one recorded session -- and a compressed model page turns into
    # decompression cost per token, invisible in every llama.cpp counter.
    # On this box the page cache IS the working set; reclaim it last.
    kernel.sysctl."vm.swappiness" = lib.mkDefault 10;
  };

  boot.loader.grub.devices = [ diskId ];
}
