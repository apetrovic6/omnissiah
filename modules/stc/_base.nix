{ config, ... }: {
  _class = "clan.service";
  manifest.name = "base";
  manifest.readme = "Base tools and settings for every NixOS machine (tag `base`).";

  roles.default.description = "Some basic tools and settings that are needed everywhere";

  roles.default.perInstance.nixosModule =
    {
      self,
      lib,
      pkgs,
      ...
    }:
    {
      # node_exporter for the cluster's Prometheus; off on RKE2 nodes, which have
      # the DaemonSet (modules/rites/node-exporter.nix).
      imports = [
        self.nixosModules.node-exporter
        # smartd + smartctl exporter, only on the hosts with disks in
        # modules/cartographa/_disks.nix (modules/rites/disk-health.nix).
        self.nixosModules.disk-health
        # Checks this host against modules/cartographa/_eol.nix (HOM-191,
        # modules/rites/end-of-life.nix).
        self.nixosModules.end-of-life
        self.nixosModules.forgejo-ephemeral-fleet
        # Tiles on the Glance Services page (modules/rites/dashboard.nix).
        self.nixosModules.dashboard
        # Only active on backup.koofrStatus.reader (modules/rites/borg-nas.nix).
        self.nixosModules.borg-nas-status
      ];

      nixpkgs.overlays = [
        self.overlays.go125-shim
        self.overlays.devenv-pin
      ];

      environment.systemPackages = with pkgs; [
        attic-client
        tree
        sbctl
        btop
        pciutils
        vim
        wget
        git
        fastfetch
        yazi
        killall
      ];

      services.openssh.settings.MaxAuthTries = 10;

      # Firmware updates (UEFI / TB / docks, etc.)
      services.fwupd.enable = true;

      nix = {
        gc = {
          automatic = true;
          dates = "daily";
          options = "--delete-older-than 10d";
        };
        optimise = {
          automatic = true;
        };
        settings = {
          trusted-users = [ "apetrovic" ];
          auto-optimise-store = true;

          # `|>` in this repository's Nix. Every Nix that evaluates the flake
          # needs it, or the file does not parse: these machines here (the
          # `base` tag; alfrost and cypramundi lack it, and are only ever
          # deployed from a workstation), the CI slot guests
          # (forgejo-runner-ephemeral.nix) in their own list, and genetor's Lix
          # as `pipe-operator`. Lix's precedence differs where `|>` meets other
          # operators, so write plain chains and parenthesise anything mixed.
          # Keep it out of magos and the rust-app-template: whatever evaluates
          # those would need the feature as well.
          extra-experimental-features = [ "pipe-operators" ];

          # cache.nixos.org is deliberately absent: nixos/modules/config/nix.nix
          # appends it (and its key) unconditionally, and these are list options
          # whose definitions concatenate rather than override. Listing it here
          # too would just make Nix query the same cache twice on every miss.
          substituters = [ "https://ncps.noosphere.uk" ];
          trusted-public-keys = [
            (builtins.readFile (self.lib.vars.shared "ncps-signing-key" "ncps-signing-key.pub"))
          ];
        };
      };

      networking.networkmanager.enable = true;

      time.timeZone = "Europe/Zagreb";
      i18n.defaultLocale = "en_US.UTF-8";
      i18n.extraLocaleSettings = {
        LC_ADDRESS = "hr_HR.UTF-8";
        LC_IDENTIFICATION = "hr_HR.UTF-8";
        LC_MEASUREMENT = "hr_HR.UTF-8";
        LC_MONETARY = "hr_HR.UTF-8";
        LC_NAME = "hr_HR.UTF-8";
        LC_NUMERIC = "hr_HR.UTF-8";
        LC_PAPER = "hr_HR.UTF-8";
        LC_TELEPHONE = "hr_HR.UTF-8";
        LC_TIME = "hr_HR.UTF-8";
      };

      fonts = {
        packages = with pkgs.nerd-fonts; [
          fira-code
          fira-mono

          jetbrains-mono
        ];
      };

      programs.dconf = {
        enable = true;
      };

      services.xserver = {
        xkb = {
          layout = "us";
          variant = "";
        };
      };
    };
}
