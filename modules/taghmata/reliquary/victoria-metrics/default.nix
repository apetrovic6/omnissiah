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

      # Ping URL of the SECOND hosted Healthchecks check (1m period, 5m grace,
      # email): the prober's Watchdog for the VictoriaMetrics alert path. Never
      # the legacy Alertmanager's check. Set it from the clipboard (a hidden
      # prompt can mangle long values):
      #   wl-paste -n | clan vars set luna victoria-metrics-heartbeat/url
      victoria-metrics-heartbeat = {
        namespace = "observability";
        prompts.url = {
          description = "Healthchecks ping URL for the VictoriaMetrics Watchdog: ";
          type = "line";
        };
        data.url = "$url";
      };
    };
  };
}
