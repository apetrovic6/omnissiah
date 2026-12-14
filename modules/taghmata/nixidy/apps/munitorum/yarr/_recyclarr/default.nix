# Recyclarr: a daily CronJob that syncs TRaSH Guides quality profiles into
# Sonarr and Radarr (the yarr media stack).
#
# The image is pinned to an exact (immutable) tag. Recyclarr 9 split into a
# long-running server and the `recyclarr` CLI; a CronJob runs the CLI one-shot.
# With no server URL configured the CLI starts its own ephemeral server, syncs
# once, and exits. The image sets RECYCLARR_SERVER_URL=http://127.0.0.1:7982 so
# `docker exec` reaches the container's own server; clearing it (empty string)
# makes the CLI start the ephemeral server instead of dialling 127.0.0.1:7982.
#
# The configuration is mounted read-only from a ConfigMap. Recyclarr 9 keeps
# regenerable data (downloaded TRaSH guide JSON, logs) in RECYCLARR_DATA_DIR
# and its sync state in RECYCLARR_STATE_DIR; both are moved onto emptyDirs so
# the root filesystem can stay read-only. State is deliberately ephemeral:
# each run re-adopts the profiles it already created by name (v9 self-healing),
# which is fine for an add-only sync.
{
  yarr,
  ...
}:
let
  inherit (yarr) namespace;

  labels = {
    app = "recyclarr";
  };

  image = "ghcr.io/recyclarr/recyclarr:9.0.0";

  # Four TRaSH Guides profiles, ADDED alongside the existing stock profiles
  # (nothing is deleted, renamed or reset; reset_unmatched_scores is
  # deliberately absent). base_url uses the in-cluster Service port 80
  # (targetPort 8989/7878). API keys are injected from the arr-api-keys Secret
  # (generated, taghmata/reliquary/arr-api-keys.nix) with !env_var.
  recyclarrYml = ''
    sonarr:
      tv:
        base_url: http://sonarr.yarr.svc:80
        api_key: !env_var SONARR_API_KEY
        quality_definition:
          type: series
        quality_profiles:
          - trash_id: 72dae194fc92bf828f32cde7744e51a1 # WEB-1080p
          - trash_id: d1498e7d189fbe6c7110ceaabb7473e6 # WEB-2160p
        # Allow x265 (owner decision 2026-12-11): TRaSH penalises x265/HEVC in
        # the 1080p profile through the "x265 (HD)" custom format
        # (trash_id 47435ece6b99a0b477caf360e79ba0bb). Override its score to 0
        # for WEB-1080p only; WEB-2160p keeps the guide's score (x265 is
        # normal there).
        custom_formats:
          - trash_ids:
              - 47435ece6b99a0b477caf360e79ba0bb # x265 (HD)
            assign_scores_to:
              - trash_id: 72dae194fc92bf828f32cde7744e51a1 # WEB-1080p
                score: 0

    radarr:
      movies:
        base_url: http://radarr.yarr.svc:80
        api_key: !env_var RADARR_API_KEY
        quality_definition:
          type: movie
        quality_profiles:
          - trash_id: d1d67249d3890e49bc12e275d989a7e9 # HD Bluray + WEB
          - trash_id: 64fb5f9858489bdac2af690e27c8f42f # UHD Bluray + WEB
        # Allow x265 (owner decision 2026-12-11): TRaSH penalises x265/HEVC in
        # the 1080p profile through the "x265 (HD)" custom format
        # (trash_id dc98083864ea246d05a42df0d05f81cc). Override its score to 0
        # for HD Bluray + WEB only; UHD Bluray + WEB keeps the guide's score.
        custom_formats:
          - trash_ids:
              - dc98083864ea246d05a42df0d05f81cc # x265 (HD)
            assign_scores_to:
              - trash_id: d1d67249d3890e49bc12e275d989a7e9 # HD Bluray + WEB
                score: 0
  '';
in
{
  applications.recyclarr = {
    sopsSecrets = [ "arr-api-keys" ];

    resources.configMaps.recyclarr-config = {
      metadata = {
        inherit namespace labels;
      };
      data."recyclarr.yml" = recyclarrYml;
    };

    resources.cronJobs.recyclarr = {
      metadata = {
        inherit namespace labels;
      };
      spec = {
        schedule = "15 4 * * *"; # daily at 04:15
        timeZone = "Europe/Zagreb";
        concurrencyPolicy = "Forbid";
        startingDeadlineSeconds = 600;
        successfulJobsHistoryLimit = 1;
        failedJobsHistoryLimit = 3;
        jobTemplate = {
          metadata.labels = labels;
          spec = {
            backoffLimit = 1;
            activeDeadlineSeconds = 3600;
            template = {
              metadata.labels = labels;
              spec = {
                restartPolicy = "Never";
                automountServiceAccountToken = false;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = 1000;
                  runAsGroup = 1000;
                  fsGroup = 1000;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  {
                    name = "recyclarr";
                    inherit image;
                    imagePullPolicy = "IfNotPresent";
                    # Keep the image ENTRYPOINT (tini + entrypoint.sh) and run
                    # the CLI one-shot. RECYCLARR_SERVER_URL is cleared in env
                    # so the CLI starts its own ephemeral server.
                    args = [
                      "recyclarr"
                      "sync"
                    ];
                    env = [
                      {
                        name = "SONARR_API_KEY";
                        valueFrom.secretKeyRef = {
                          name = "arr-api-keys";
                          key = "SONARR_API_KEY";
                        };
                      }
                      {
                        name = "RADARR_API_KEY";
                        valueFrom.secretKeyRef = {
                          name = "arr-api-keys";
                          key = "RADARR_API_KEY";
                        };
                      }
                      # v9 one-shot: an empty (non-set) server URL makes the
                      # CLI start its own ephemeral server instead of dialling
                      # the image's RECYCLARR_SERVER_URL default.
                      {
                        name = "RECYCLARR_SERVER_URL";
                        value = "";
                      }
                      {
                        name = "RECYCLARR_CONFIG_DIR";
                        value = "/config";
                      }
                      {
                        name = "RECYCLARR_DATA_DIR";
                        value = "/data";
                      }
                      {
                        name = "RECYCLARR_STATE_DIR";
                        value = "/state";
                      }
                      {
                        name = "TZ";
                        value = "Europe/Zagreb";
                      }
                    ];
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      capabilities.drop = [ "ALL" ];
                    };
                    # Recyclarr is a short-lived .NET CLI: keep the request
                    # small, bound memory only.
                    resources = {
                      requests = {
                        cpu = "50m";
                        memory = "128Mi";
                      };
                      limits.memory = "256Mi";
                    };
                    volumeMounts = [
                      {
                        name = "config";
                        mountPath = "/config";
                        readOnly = true;
                      }
                      {
                        name = "data";
                        mountPath = "/data";
                      }
                      {
                        name = "state";
                        mountPath = "/state";
                      }
                      {
                        name = "tmp";
                        mountPath = "/tmp";
                      }
                    ];
                  }
                ];
                volumes = [
                  {
                    name = "config";
                    configMap.name = "recyclarr-config";
                  }
                  {
                    name = "data";
                    emptyDir = { };
                  }
                  {
                    name = "state";
                    emptyDir = { };
                  }
                  {
                    name = "tmp";
                    emptyDir = { };
                  }
                ];
              };
            };
          };
        };
      };
    };
  };
}
