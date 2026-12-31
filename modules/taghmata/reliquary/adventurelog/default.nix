{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # Django's secret key (regenerating it logs everyone out and stops API
      # keys) and the first start's `admin` password. The Pocket ID client comes
      # from OpenTofu instead (`adventurelog-oidc`,
      # ../../_tofunix/pharos/clients.nix).
      adventurelog-secret = {
        namespace = "adventurelog";
        random = {
          key = "-hex 32";
          admin = "-hex 16";
        };
        data = {
          secret-key = "$key";
          admin-password = "$admin";
        };
      };
    };
  };
}
