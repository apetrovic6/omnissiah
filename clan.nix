let
  inherit ((import ./modules/cartographa/_cartographa.nix).backup) nas clients;
in
{
  # Ensure this is unique among all clans you want to use.
  meta.name = "omnissiah";
  meta.domain = "omnissiah";

  imports = [ ./inventory/machines.nix ];

  # The roles built here (`@imperium/<role>`: base, workstation, dev, gaming,
  # laptop, taghmata, log-shipping, offsite-monitoring) register themselves
  # and their instances from modules/stc/.
  #
  # Docs: See https://docs.clan.lol/reference/clanServices
  inventory.instances = {
    # Backups (docs/manual.md "Backups", HOM-24): every machine in `backup.clients`
    # (modules/cartographa/_chart.nix) sends its `clan.core.state` folders to its
    # own repository on the NAS's append-only borg container. The NAS is not a
    # clan machine, so there is no server role: each client gets an external
    # destination `nas`, hence the unit borgbackup-job-nas. Per machine, the
    # `borgbackup` vars generator makes the ssh key and the repokey passphrase
    # (`clan vars generate <machine>`, no prompts). What clan-core's service
    # hard-codes (retention, append-only init, host key, metrics) is overridden
    # in ./modules/rites/_borgbackup-client.nix.
    borgbackup = {
      module = {
        name = "borgbackup";
        input = "clan-core";
      };

      roles.client.machines = builtins.mapAttrs (machine: startAt: {
        settings = {
          inherit startAt;
          destinations.nas.repo = "ssh://${nas.user}@${nas.host}:${toString nas.port}${nas.base}/${machine}";
        };
      }) clients;

      roles.client.extraModules = [ ./modules/rites/_borgbackup-client.nix ];
    };

    # Docs: https://docs.clan.lol/reference/clanServices/admin/
    # Admin service for managing machines
    # This service adds a root password and SSH access.
    admin = {
      roles.default.tags.all = { };
      roles.default.settings.allowedKeys = {
        # Insert the public key that you want to use for SSH access.
        # All keys will have ssh access to all machines ("tags.all" means 'all machines').
        # Alternatively set 'users.users.root.openssh.authorizedKeys.keys' in each machine
        "admin" = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOuTvHKw/dHSm0NLjCQsk/9sPyNRerLB/wWuwitVpvdg";
      };
    };

    apetrovic-user = {
      module.name = "users";
      roles.default.tags.workstation = { };
      roles.default.settings = {
        user = "apetrovic";
        prompt = true;
        share = true;
        groups = [
          "wheel" # Allow using 'sudo'
          "networkmanager" # Allows to manage network connections.
          "video" # Allows to access video devices.
          "input" # Allows to access input devices.
          "qemu"
          "libvirtd"
          "kvm"
          "adb"
          "podman"
          "docker"
          "dialout"
        ];
      };

      roles.default.extraModules = [ ./users/apetrovic/home.nix ];
    };

    stygies-user = {
      module.name = "users";
      roles.default.machines.stygies = { };
      roles.default.settings = {
        user = "apetrovic";
        prompt = true;
        groups = [ "wheel" ];
      };
      roles.default.extraModules = [ ./users/apetrovic/home-stygies.nix ];
    };

    # Docs: https://docs.clan.lol/reference/clanServices/zerotier/
    # The lines below will define a zerotier network and add all machines as 'peer' to it.
    # !!! Manual steps required:
    #   - Define a controller machine for the zerotier network.
    #   - Deploy the controller machine first to initialize the network.
    # zerotier = {
    # Replace with the name (string) of your machine that you will use as zerotier-controller
    # See: https://docs.zerotier.com/controller/
    # Deploy this machine first to create the network secrets
    # roles.controller.machines."__YOUR_CONTROLLER__" = {};
    # Peers of the network
    # tags.all means 'all machines' will joined
    # roles.peer.tags.all = {};
    # };

    # Docs: https://docs.clan.lol/reference/clanServices/tor/
    # Tor network provides secure, anonymous connections to your machines
    # All machines will be accessible via Tor as a fallback connection method
    tor = {
      roles.server.tags.nixos = { };
    };
  };

  # Additional NixOS configuration can be added here.
  # machines/jon/configuration.nix will be automatically imported.
  # See: https://docs.clan.lol/guides/more-machines/#automatic-registration
  machines = {
    enginseer =
      {
        config,
        pkgs,
        ...
      }:
      {
        environment.systemPackages = with pkgs; [ btop ];

        users.users.root.openssh.authorizedKeys.keys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOuTvHKw/dHSm0NLjCQsk/9sPyNRerLB/wWuwitVpvdg" # elided
        ];
      };
  };
}
