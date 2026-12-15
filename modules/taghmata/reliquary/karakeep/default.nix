{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      karakeep-meilisearch-secret = {
        namespace = "karakeep";
        random.secret = "-base64 36";
        data.MEILI_MASTER_KEY = "$secret";
      };

      karakeep-secret = {
        namespace = "karakeep";
        random = {
          secret = "-base64 36";
          nextpublicsecret = "-base64 36";
        };
        data = {
          NEXTAUTH_SECRET = "$secret";
          NEXT_PUBLIC_SECRET = "$nextpublicsecret";
        };
      };

      # The Pocket ID OIDC client id/secret used to be prompted here; OpenTofu
      # now writes them to the `karakeep-oidc` Secret (clients.nix `karakeep`),
      # which the app already reads via envFrom.
    };
  };
}
