# Adopt the existing yarr integrations. The wrapper forwards provider API
# traffic; the apps use Kubernetes Services to talk to each other.
{
  config,
  lib,
  noosphere,
  pkgs,
  relic,
  vars,
  ...
}:
let
  ports = import ../_yarr-endpoints.nix;
  apiKey = app: relic "arr_api_keys" "spec.secretTemplates.0.stringData.${lib.toUpper app}_API_KEY";
  providerFor = app: {
    url = "http://127.0.0.1:${toString ports.${app}}";
    api_key = apiKey app;
  };
  service = app: "${app}.yarr.svc.cluster.local";

  application = app: name: sync_categories: {
    inherit name sync_categories;
    api_key = apiKey app;
    base_url = "http://${service app}";
    prowlarr_url = "http://${service "prowlarr"}";
    sync_level = "fullSync";
    tags = [ ];
  };

  sabnzbd = {
    name = "SABnzbd";
    api_key = apiKey "sabnzbd";
    enable = true;
    host = service "sabnzbd";
    port = 80;
    priority = 1;
    remove_completed_downloads = true;
    remove_failed_downloads = true;
    tags = [ ];
    use_ssl = false;
  };

  seerrConnection = app: {
    name = lib.toSentenceCase app;
    hostname = service app;
    port = 80;
    api_key = apiKey app;
    use_ssl = false;
    active_profile_id = 7;
    is_4k = false;
    is_default = true;
    external_url = "https://${app}.${noosphere.domain}";
    sync_enabled = true;
    prevent_search = false;
    tag_requests = true;
    tags = [ ];
  };

  syncIndexers = pkgs.writeShellApplication {
    name = "sync-yarr-indexers";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      command_url="http://127.0.0.1:${toString ports.prowlarr}/api/v1/command"
      request() {
        printf 'X-Api-Key: %s\n' "$PROWLARR_API_KEY" |
          curl --silent --show-error --fail --max-time 10 -H @- "$@"
      }
      id=$(request -H "Content-Type: application/json" \
        -d '{"name":"ApplicationIndexerSync","forceSync":true}' "$command_url" |
        jq -er '.id | select(type == "number")')

      for (( i = 0; i < 60; i++ )); do
        status=$(request "$command_url/$id" | jq -er '.status')
        case "$status" in
          completed) exit 0 ;;
          queued|started) sleep 1 ;;
          *) echo "Prowlarr indexer sync $id ended with status $status" >&2; exit 1 ;;
        esac
      done
      echo "Prowlarr indexer sync $id did not finish in time" >&2
      exit 1
    '';
  };
in
{
  reliquary.arr_api_keys.generator = "arr-api-keys";

  provider = {
    sonarr.default = providerFor "sonarr";
    radarr.default = providerFor "radarr";
    prowlarr.default = providerFor "prowlarr";
    seerr.default.url = "http://127.0.0.1:${toString ports.seerr}";
  };

  resource = {
    prowlarr_application_sonarr.sonarr =
      application "sonarr" "Sonarr" [
        5000
        5010
        5020
        5030
        5040
        5045
        5050
        5090
      ]
      // {
        anime_sync_categories = [ 5070 ];
      };
    prowlarr_application_lidarr.lidarr = application "lidarr" "Lidarr" [
      3000
      3010
      3030
      3040
      3050
      3060
    ];
    prowlarr_application_radarr.radarr = application "radarr" "Radarr" [
      2000
      2010
      2020
      2030
      2040
      2045
      2050
      2060
      2070
      2080
      2090
    ];

    sonarr_download_client_sabnzbd.sabnzbd = sabnzbd // {
      tv_category = "tv";
      recent_tv_priority = -100;
      older_tv_priority = -100;
    };
    radarr_download_client_sabnzbd.sabnzbd = sabnzbd // {
      url_base = "/";
      movie_category = "movies";
      recent_movie_priority = -100;
      older_movie_priority = -100;
    };
    # Lidarr's provider rejects UsenetDownloadProtocol when reading the
    # existing client; rotate its SABnzbd key in the Lidarr UI instead.

    seerr_sonarr.sonarr = seerrConnection "sonarr" // {
      active_profile_name = "WEB-1080p";
      active_directory = "/data/media/tv";
      anime_series_type = "anime";
      anime_tags = [ ];
      enable_season_folders = true;
      monitor_new_items = "all";
      series_type = "standard";
    };
    seerr_radarr.radarr = seerrConnection "radarr" // {
      active_profile_name = "HD Bluray + WEB";
      active_directory = "/data/media/movies";
      minimum_availability = "released";
    };
  };

  # The normal application update treats downstream masked apiKey fields as
  # unchanged. Run the same forced sync as Prowlarr's "Sync App Indexers"
  # button after rotation. ToFunix generates provider resources but has no
  # schema for OpenTofu's builtin terraform_data or its provisioner.
  finalJson = builtins.toJSON (
    config.final
    // {
      resource = config.final.resource // {
        terraform_data.yarr_indexer_key_sync = {
          triggers_replace = builtins.hashFile "sha256" (vars.shared "arr-api-keys" "arr-api-keys");
          depends_on = [
            "prowlarr_application_sonarr.sonarr"
            "prowlarr_application_radarr.radarr"
            "prowlarr_application_lidarr.lidarr"
          ];
          provisioner.local-exec = {
            command = lib.getExe syncIndexers;
            environment.PROWLARR_API_KEY = apiKey "prowlarr";
          };
        };
      };
    }
  );

  importBlocks = [
    {
      to = "prowlarr_application_sonarr.sonarr";
      id = "1";
    }
    {
      to = "prowlarr_application_lidarr.lidarr";
      id = "2";
    }
    {
      to = "prowlarr_application_radarr.radarr";
      id = "3";
    }
    {
      to = "sonarr_download_client_sabnzbd.sabnzbd";
      id = "1";
    }
    {
      to = "radarr_download_client_sabnzbd.sabnzbd";
      id = "1";
    }
    {
      to = "seerr_sonarr.sonarr";
      id = "0";
    }
    {
      to = "seerr_radarr.radarr";
      id = "0";
    }
  ];
}
