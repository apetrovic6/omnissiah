# Sonarr/Radarr API keys for Recyclarr, the CronJob that syncs TRaSH Guides
# profiles into the yarr apps. Both keys are read from each app's
# /config/config.xml and stored in one SopsSecret, `recyclarr-arr-keys`, in the
# yarr namespace.
{
  self,
  lib,
  ...
}:
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = lib.mkMerge [
      (self.lib.mkSopsGenerators pkgs {
        # One generator, two prompts: entering one key never re-prompts the
        # other. The prompts are persisted (see glance's mkTokenSecret), so
        # `clan vars generate terra` reuses the piped value instead of re-asking
        # at the hidden prompt. `check` refuses anything that is not exactly 32
        # lowercase hex characters — the *arr API key format — so a paste with a
        # stray newline or the wrong key never reaches the cluster.
        recyclarr-arr-keys = {
          namespace = "yarr";
          prompts.sonarr-api-key = {
            description = "Sonarr API key (32 lowercase hex characters from /config/config.xml)";
            persist = true;
          };
          prompts.radarr-api-key = {
            description = "Radarr API key (32 lowercase hex characters from /config/config.xml)";
            persist = true;
          };
          setup = ''
            value=''${sonarr_api_key}
            if ! [[ "$value" =~ ^[0-9a-f]{32}$ ]]; then
              echo "expected a 32-character lowercase hex API key for Sonarr (got ''${#value} characters)" >&2
              exit 1
            fi
            sonarr=''${value}
            value=''${radarr_api_key}
            if ! [[ "$value" =~ ^[0-9a-f]{32}$ ]]; then
              echo "expected a 32-character lowercase hex API key for Radarr (got ''${#value} characters)" >&2
              exit 1
            fi
            radarr=''${value}
          '';
          data = {
            SONARR_API_KEY = "$sonarr";
            RADARR_API_KEY = "$radarr";
          };
        };
      })
      {
        # The persisted copies only exist to be reused by `clan vars generate`.
        # The cluster gets the values from the SopsSecret, so they are never
        # placed on the servers.
        recyclarr-arr-keys.files.sonarr-api-key.deploy = false;
        recyclarr-arr-keys.files.radarr-api-key.deploy = false;
      }
    ];
  };
}
