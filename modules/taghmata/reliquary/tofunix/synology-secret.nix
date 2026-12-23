{ self, ... }:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      tofunix-synology-secret = {
        recipient = ownerAgePq;
        prompts = {
          user = {
            description = "Dedicated Synology DSM administrator for tofunix";
            type = "line";
          };
          password = {
            description = "Password of the Synology DSM administrator";
            type = "line";
          };
          otp_secret = {
            description = "Base32 TOTP seed of the Synology DSM administrator (not the URI or current code)";
            type = "line";
          };
        };
        data = {
          user = "$user";
          password = "$password";
          otp_secret = "$otp_secret";
        };
      };
    };
  };
}
