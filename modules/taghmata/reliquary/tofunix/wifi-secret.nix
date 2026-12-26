{ self, ... }:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # The home Wi-Fi (../../_tofunix/network/wifi.nix). The name is kept out
      # of the public repository too: SSIDs are mapped to addresses.
      tofunix-wifi-secret = {
        # Read only by tofu's sops provider on the owner's workstation, so
        # post-quantum only (HOM-248).
        recipient = ownerAgePq;
        prompts = {
          ssid = {
            description = "Wi-Fi network name (SSID)";
            type = "line";
          };
          passphrase = {
            description = "Wi-Fi passphrase, 8 to 63 characters";
            type = "hidden";
          };
        };
        data = {
          ssid = "$ssid";
          passphrase = "$passphrase";
        };
      };
    };
  };
}
