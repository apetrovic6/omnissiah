{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # Shared secret mounted as file:///etc/vm/snapshot-auth/key into VMSingle
      # (protecting /snapshot/* and admin mutation endpoints) and passed to the
      # nightly vmbackup CronJob. Generate before syncing PR 2:
      #   clan vars generate luna --generator victoria-metrics-snapshot-auth
      victoria-metrics-snapshot-auth = {
        namespace = "observability";
        random.key = "-hex 32";
        data.key = "$key";
      };
    };
  };
}
