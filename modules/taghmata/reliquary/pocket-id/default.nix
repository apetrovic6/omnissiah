{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      pocket-id-encryption-key = {
        namespace = "pocket-id";
        random.secret = "-base64 32";
        data.encryption-key = "$secret";
      };

      # Pocket ID's STATIC_API_KEY (HOM-230): an admin API key that belongs
      # to no user and never expires, for tofunix. Unlike the personal key it
      # replaced (tofunix-pocketid-secret, removed), it can't expire into 401s on
      # every pocketid_* resource. It holds every admin permission and skips
      # the passkey check, so treat it like a root password.
      #
      # One var for both holders: the pod reads the Secret, and tofunix reads
      # the same file as a relic (_tofunix/conduits.nix), as it does with
      # arr-api-keys. Its own generator, so regenerating it rotates nothing
      # else. To rotate: regenerate, commit, let Argo CD restart Pocket ID.
      pocket-id-static-api-key = {
        namespace = "pocket-id";
        random.key = "-hex 32";
        data.STATIC_API_KEY = "$key";
      };
    };
  };
}
