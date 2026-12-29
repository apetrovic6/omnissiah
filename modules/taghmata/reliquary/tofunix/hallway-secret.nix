{ self, ... }:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # The password of the `tofu` user on the hallway access point
      # (../../_tofunix/hallway/device.nix). Made here and typed into the
      # device once (docs/manual.md "Hallway repeater (HOM-95)").
      tofunix-hallway-secret = {
        # Read only by tofu's sops provider on the owner's workstation, so
        # post-quantum only (HOM-248).
        recipient = ownerAgePq;
        random.password = "-hex 16";
        data.password = "$password";
      };
    };
  };
}
