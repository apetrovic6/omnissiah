{ self, ... }:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # HT's PPPoE login (../../_tofunix/network/wan.nix). A placeholder until the
      # cutover day, the only time HT gives it: docs/manual.md "PPPoE, applied
      # while off". Then keep a copy in the offline kit: without it there is no
      # internet after a rebuild.
      tofunix-pppoe-secret = {
        # Read only by tofu's sops provider on the owner's workstation, so
        # post-quantum only (HOM-248).
        recipient = ownerAgePq;
        prompts = {
          username = {
            description = "PPPoE username from HT";
            type = "line";
          };
          password = {
            description = "PPPoE password from HT";
            type = "hidden";
          };
        };
        data = {
          username = "$username";
          password = "$password";
        };
      };
    };
  };
}
