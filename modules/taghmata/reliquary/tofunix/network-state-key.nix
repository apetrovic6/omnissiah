{ self, ... }:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # The passphrase the network configuration's state and plans are
      # encrypted with, and the hallway repeater's
      # (../../_tofunix/patterns/encrypted-state.nix). The
      # `tofunix.network` and `.hallway` wrappers decrypt it for each run. Losing it
      # loses the states; regenerating it makes the existing ones unreadable.
      tofunix-network-state-key = {
        # Only the owner's workstation decrypts it, so post-quantum only
        # (HOM-248). An X25519 recipient beside it would undo that.
        recipient = ownerAgePq;
        random.passphrase = "-hex 32";
        data.passphrase = "$passphrase";
      };
    };
  };
}
