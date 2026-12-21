{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # The RouterOS login of the network configuration
      # (../../_tofunix/network/conduits.nix).
      tofunix-routeros-secret = {
        prompts = {
          hosturl = {
            description = "URL of the router's REST API, e.g. https://192.168.88.1";
            type = "line";
          };
          username = {
            description = "RouterOS user for tofunix";
            type = "line";
          };
          password = {
            description = "Password of the RouterOS user";
            type = "hidden";
          };
        };
        data = {
          hosturl = "$hosturl";
          username = "$username";
          password = "$password";
        };
      };
    };
  };
}
