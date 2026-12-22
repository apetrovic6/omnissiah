{ self, ... }:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # The passphrase the network configuration's state and plans are
      # encrypted with (../../_tofunix/network/default.nix). The
      # `tofunix.network` wrapper decrypts it for each run. Losing it loses
      # the state; regenerating it makes the existing state unreadable.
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
