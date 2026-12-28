{ self, ... }:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
  # The passphrases OpenTofu states are encrypted with: the estate's
  # (tofunix-state-key), and the network's and hallway repeater's
  # (tofunix-network-state-key). Only the owner's workstation
  # decrypts them, so post-quantum only (HOM-248); an X25519 recipient beside it
  # would undo that. Losing or regenerating a key makes its state unreadable:
  # rotate with the fallback rollover (docs/manual.md "OpenTofu"), never
  # --regenerate.
  stateKey = {
    recipient = ownerAgePq;
    random.passphrase = "-hex 32";
    data.passphrase = "$passphrase";
  };
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      tofunix-network-state-key = stateKey;
      tofunix-state-key = stateKey;
    };
  };
}
