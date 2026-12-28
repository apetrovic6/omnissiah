{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # Signs KitchenOwl's login tokens: regenerating it logs everyone out.
      # The Pocket ID client comes from OpenTofu instead (`kitchenowl-oidc`,
      # ../../_tofunix/pharos/clients.nix).
      kitchenowl-secret = {
        namespace = "kitchenowl";
        random.secret = "-hex 32";
        data.jwt-secret-key = "$secret";
      };
    };
  };
}
