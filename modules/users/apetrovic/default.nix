# apetrovic, the operator: the clan user on every workstation and on stygies,
# and the Home Manager features their homes are built from.
#
# The NixOS and darwin glue (_home.nix, _home-stygies.nix, _home-darwin.nix)
# sets up home-manager.users.apetrovic and pulls in the features below by
# name through `self.homeModules.<name>` (declared in ../default.nix). The
# users instances and genetor (machines/genetor/configuration.nix) take the
# glue by path: an inventory entry has to stay serialisable, and the clan CLI
# reads it.
{
  flake.homeModules = {
    # The workstations' home (NixOS) and genetor's (darwin).
    apetrovic = ./_home-configuration.nix;
    apetrovic-darwin = ./_home-configuration-darwin.nix;

    apetrovic-git = ./_git.nix;
    apetrovic-ssh = ./_ssh.nix;
    apetrovic-firefox = ./_firefox;
    go-cache-trim = ./_go-cache-trim.nix;
  };

  clan.inventory.instances = {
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

      roles.default.extraModules = [ ./_home.nix ];
    };

    stygies-user = {
      module.name = "users";
      roles.default.machines.stygies = { };
      roles.default.settings = {
        user = "apetrovic";
        prompt = true;
        groups = [ "wheel" ];
      };
      roles.default.extraModules = [ ./_home-stygies.nix ];
    };
  };
}
