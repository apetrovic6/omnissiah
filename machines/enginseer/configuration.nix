{
  self,
  lib,
  config,
  pkgs,
  ...
}:
let
  diskId = "/dev/disk/by-id/nvme-WD_PC_SN560_SDDPNQE-1T00-1102_23461C801092";
in
{
  imports = [
    self.nixosModules.workstation-host
    self.inputs.nixos-hardware.nixosModules.asus-zephyrus-gu605my
    # The FULL nixarchy desktop: nixarchy's own NixOS and home-manager
    # modules, Install menu and all. Replaces magos.nixosModules.omarchy (the
    # package-only port); the two must never be imported together. To go back,
    # revert the commit that swapped them, or boot the previous generation.
    self.inputs.magos.nixosModules.nixarchy
    ./llama-swap.nix
    ./strata.nix
  ];

  magos.nixarchy = {
    enable = true;
    user = "apetrovic";

    # Apps from Omarchy's Install menu, declared here instead of picked there.
    # Ids are nixarchy's data/apps.nix (zen, ghostty, vscode, _1password, ...).
    # The menu's own Install/Apply is not wired to this flake, so use this.
    apps = {
      # zen.enable = true;
    };

    # nixarchy's bundled services: tailscale, syncthing, openssh, boxes,
    # devenv, microvm, open-webui, agent-local.
    services = {
      # syncthing.enable = true;
    };
  };

  # Lets theme switches tint Chromium/Chrome/Brave by giving this user the
  # browsers' policy directories (/etc/<browser>/policies/managed). That also
  # lets anything running as this user set browser policy machine-wide -- fine
  # here only because this laptop has a single user. Without it every theme
  # switch notifies that the browser theme could not be set.
  programs.nixarchy.browserThemeUser = "apetrovic";

  # Stylix's GTK target declares ~/.config/gtk-{3,4}.0/gtk.css through
  # home-manager, and omatheme's hyprchroma rewrites that same file -- it turns
  # the symlink into a real file with `@import url("hyprchroma.css");` added at
  # the top, keeping stylix's rules below it. home-manager then backs the file
  # up on every activation, and from the second deploy on the old .bak is in
  # the way and activation fails ("would be clobbered by backing up").
  #
  # force = overwrite without a backup. Safe because hyprchroma only layers on
  # top: home-manager puts stylix's file back, and hyprchromad re-adds its
  # import when it restarts at the end of the same activation.
  home-manager.users.apetrovic.xdg.configFile = {
    "gtk-3.0/gtk.css".force = true;
    "gtk-4.0/gtk.css".force = true;
  };

  # Intel + NVIDIA. Bus IDs read from sysfs and converted to decimal.
  hardware.nvidia.prime = {
    offload.enable = true;
    offload.enableOffloadCmd = true; # gives you `nvidia-offload <cmd>`
    intelBusId = "PCI:0:2:0";
    nvidiaBusId = "PCI:1:0:0";
  };
  # Or sync mode instead -- dGPU drives everything: best performance,
  # worst battery. The two are mutually exclusive; pick one.
  #   hardware.nvidia.prime.sync.enable = true;

  nixpkgs.config.permittedInsecurePackages = [ "electron-39.8.10" ];

  # RTX 4070 Laptop (Ada, 8.9): the cuda-packages set llama.cpp and Strata come
  # from (modules/rites/cuda.nix), built for this card only and in that
  # flake's CI, never here.
  services.imperium.cuda.arch = "sm89";

  boot.loader.grub.devices = [ diskId ];

  # ── DNS: the LAN's Blocky resolvers for the internal zones, Quad9 for the rest ──
  # This machine only. modules/stc/_workstation.nix pins the LAN resolvers (Blocky)
  # alone, which is right for a desktop that never leaves the LAN; this is a
  # laptop, and with a single unreachable nameserver it loses DNS entirely on
  # any other network.
  #
  # A local dnsmasq does the splitting, rather than listing Blocky and
  # Quad9 as two peer nameservers.
  #
  # Two peers does not work: systemd-resolved keeps ONE active server at a
  # time (resolvectl calls it "Current DNS Server") and only ever rotates
  # *away* from it on failure, never back. One transient .105 timeout -- wifi
  # resuming, boot ordering, roaming off and back -- parks the machine on
  # Quad9 until resolved is restarted, and Quad9 answers the internal zones
  # with their public Pangolin address (152.53.34.16) instead of the LAN one.
  # Observed here: .105 pingable and answering dig directly, while
  # `resolvectl query forge.ugalabugala.org` still returned 152.53.34.16.
  # `resolvectl reset-server-features` does not clear it (that only resets
  # feature probing); only `systemctl restart systemd-resolved` does.
  #
  # Routing by domain removes the choice entirely: the internal zones can only
  # ever go to Blocky, everything else only ever to Quad9. systemd-resolved
  # cannot express this on its own -- global DNS= is a flat list with no
  # per-server domain routing.
  #
  # Off the home LAN the internal zones simply fail to resolve (Blocky is
  # unreachable) while everything public still works, which is the intended
  # behaviour for a laptop.
  services.dnsmasq = {
    enable = true;

    # The module would otherwise register 127.0.0.1 through resolvconf and
    # fight systemd-resolved over /etc/resolv.conf. resolved stays the stub
    # resolver on 127.0.0.53; it is pointed at dnsmasq via networking.nameservers
    # below.
    resolveLocalQueries = false;

    settings = {
      # resolved already owns 127.0.0.53:53 and 127.0.0.54:53, so bind the
      # plain loopback address only. Without bind-interfaces dnsmasq takes
      # 0.0.0.0:53 and collides with it.
      listen-address = "127.0.0.1";
      bind-interfaces = true;

      # Critical: /etc/resolv.conf points at resolved's stub, so reading it
      # would make dnsmasq forward back into resolved and loop.
      no-resolv = true;

      # Each internal zone goes to every LAN Blocky (cartographa lan.resolvers:
      # cerberus, ryza, servitor), so one resolver down or restarting does not
      # take the internal names away: dnsmasq tries the next server for that
      # zone. The bare address last is the default for everything else.
      server =
        lib.concatMap (zone: map (resolver: "/${zone}/${resolver}") self.lib.lan.resolvers) [
          self.lib.lab.domain
          # <host>.omnissiah.internal, k8s.… (the kubeconfigs' API server) among them.
          self.lib.lan.domain
          "noosphere.uk"
          "keksic.xyz"
        ]
        ++ [ "9.9.9.9" ];

      # Blocky serves no 1.168.192.in-addr.arpa zone, so reverse lookups of
      # LAN addresses would otherwise be forwarded to Quad9. Answer them
      # NXDOMAIN locally instead of leaking the internal addressing.
      bogus-priv = true;

      cache-size = 1000;
    };
  };

  # Point resolved at dnsmasq. One upstream, so there is no server selection
  # left for resolved to get stuck on -- the routing happens a hop later.
  #
  # mkForce rather than appending: networking.nameservers is a list option, so
  # without it this merges with workstation.nix's ["192.168.1.105"] entry and
  # resolved would go back to picking between two servers.
  networking.nameservers = lib.mkForce [ "127.0.0.1" ];

  # Without this the nameservers above are quietly overridden on wifi.
  #
  # workstation.nix sets networkmanager.dns = "none", but that key only stops
  # NM writing /etc/resolv.conf. Pushing DNS into systemd-resolved over D-Bus
  # is governed by a *separate* key, main.systemd-resolved, which defaults to
  # true -- so NM keeps registering the DHCP server as a per-link resolver.
  # Observed on this machine: `resolvectl` showed wlo1 with DNS 192.168.1.1
  # and "Default Route: yes" winning over the global 192.168.1.105, while
  # NetworkManager logged `dns-sd-resolved[...]: send-updates SetLinkDomains`.
  networking.networkmanager.settings.main.systemd-resolved = false;
}
