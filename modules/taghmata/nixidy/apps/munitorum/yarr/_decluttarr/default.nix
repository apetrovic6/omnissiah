# Decluttarr (HOM-267): cleans stuck Sonarr, Radarr and Lidarr download queue
# items (failed downloads, failed imports, missing files, orphans).
#
# Pinned by multi-arch OCI index digest (linux/amd64+arm64) at v2.2.0.
# main.py runs an infinite polling loop with no one-shot CLI mode, so this is a
# single-replica Deployment with Recreate strategy rather than a CronJob.
#
# The image has no USER directive (runs as root by default), so pod
# securityContext sets numeric uid/gid/fsGroup 65532 to satisfy runAsNonRoot.
# src/utils/log_setup.py unconditionally opens ./logs/logs.txt with a
# RotatingFileHandler (50 MiB x 2 backups), so /app/logs is a bounded emptyDir
# alongside /tmp to keep the root filesystem read-only.
#
# The arr-api-keys Secret is owned by recyclarr; this Deployment only references
# SONARR_API_KEY, RADARR_API_KEY and LIDARR_API_KEY and injects them into
# config.yaml at runtime via pyyaml_env_tag's !ENV tag (no key in ConfigMap,
# render or logs). download_clients.sabnzbd is deliberately omitted: none of the
# enabled jobs use it, and Decluttarr's SABnzbd client puts the API key in URL
# query parameters that requests.HTTPError prints on HTTP errors.
#
# docs/manual.md "Decluttarr (HOM-267)".
{
  yarr,
  ...
}:
let
  inherit (yarr) namespace;

  labels = {
    app = "decluttarr";
  };

  image = "ghcr.io/manimatter/decluttarr:v2.2.0@sha256:fd3dc206c17df32190cda1bed2ef3ee1cb9726bd108aa7e97e83e47cb3e72d78";

  # Only Usenet-safe *arr queue jobs are enabled.
  # - Torrent-only (off): remove_bad_files, remove_done_seeding,
  #   remove_metadata_missing, remove_stalled (qBittorrent stalledDL only).
  # - remove_slow (off): a long internet outage would blocklist good releases;
  #   SabnzbdQueueStalled already alerts on a stalled queue.
  # - remove_unmonitored (off): without qBittorrent's protected_tag, it would
  #   cancel manually-grabbed unmonitored downloads.
  # - search_missing, search_unmet_cutoff, detect_deletions (off): out of scope
  #   (and inotify does not propagate remote NFS deletes).
  decluttarrYaml = ''
    general:
      # VERBOSE while in test mode so removal_handler.py logs the matched
      # statusMessages for remove_failed_imports; switch back to INFO when
      # going live.
      log_level: VERBOSE
      # Deliberate safety gate: while true, common.py/make_request() intercepts
      # every PUT/POST/DELETE (including DELETE /queue/{id}?blocklist=...) and
      # returns a local DummyResponse without sending any request. Flipping
      # this to false turns on live removal and blocklisting on the next
      # rollout (docs/manual.md "Decluttarr (HOM-267)").
      test_run: true
      timer: 10

    jobs:
      remove_failed_downloads:
      remove_failed_imports:
        message_patterns:
          - "Not a Custom Format upgrade for existing*"
          - "Not an upgrade for existing*"
          - "*Found potentially dangerous file with extension*"
          - "Invalid video file*"
          - "No files found are eligible for import*"
          - "One or more episodes expected in this release were not imported or missing from the release"
      remove_missing_files:
      remove_orphans:

    instances:
      sonarr:
        - base_url: "http://sonarr.yarr.svc:80"
          api_key: !ENV SONARR_API_KEY
      radarr:
        - base_url: "http://radarr.yarr.svc:80"
          api_key: !ENV RADARR_API_KEY
      lidarr:
        - base_url: "http://lidarr.yarr.svc:80"
          api_key: !ENV LIDARR_API_KEY
  '';

  apiKeyEnv =
    map
      (key: {
        name = key;
        valueFrom.secretKeyRef = {
          name = "arr-api-keys";
          inherit key;
        };
      })
      [
        "SONARR_API_KEY"
        "RADARR_API_KEY"
        "LIDARR_API_KEY"
      ];
in
{
  applications.decluttarr = {
    resources.configMaps.decluttarr-config = {
      metadata = {
        inherit namespace labels;
      };
      data."config.yaml" = decluttarrYaml;
    };

    resources.deployments.decluttarr = {
      metadata = {
        inherit namespace labels;
      };
      spec = {
        replicas = 1;
        strategy.type = "Recreate";
        selector.matchLabels = labels;
        template = {
          metadata = {
            inherit labels;
            annotations = {
              "checksum/arr-api-keys" = yarr.apiKeysChecksum;
              "checksum/config" = builtins.hashString "sha256" decluttarrYaml;
            };
          };
          spec = {
            priorityClassName = "best-effort-apps";
            automountServiceAccountToken = false;
            securityContext = {
              runAsNonRoot = true;
              # The image leaves USER unset (root); run as an unprivileged numeric uid.
              runAsUser = 65532;
              runAsGroup = 65532;
              fsGroup = 65532;
              seccompProfile.type = "RuntimeDefault";
            };
            containers = [
              {
                name = "decluttarr";
                inherit image;
                imagePullPolicy = "IfNotPresent";
                env = apiKeyEnv ++ [
                  {
                    name = "PYTHONDONTWRITEBYTECODE";
                    value = "1";
                  }
                  {
                    name = "PYTHONUNBUFFERED";
                    value = "1";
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
                # CPython 3.10 + requests/PyYAML/watchdog polling three *arr
                # queues every 10 minutes (~35-50 MiB RSS steady state): keep
                # the request small, bound memory against arena growth or a
                # leak, no CPU limit (HOM-52 style).
                resources = {
                  requests = {
                    cpu = "10m";
                    memory = "64Mi";
                  };
                  limits.memory = "192Mi";
                };
                volumeMounts = [
                  {
                    name = "config";
                    mountPath = "/app/config";
                    readOnly = true;
                  }
                  {
                    name = "logs";
                    mountPath = "/app/logs";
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
                configMap.name = "decluttarr-config";
              }
              {
                name = "logs";
                emptyDir.sizeLimit = "200Mi";
              }
              {
                name = "tmp";
                emptyDir.sizeLimit = "16Mi";
              }
            ];
          };
        };
      };
    };

    # Headless cleaner: no ingress; egress only to CoreDNS and the three *arr
    # pods it polls. Calico evaluates NetworkPolicy after Service DNAT, so the
    # rules match the container ports (8989/7878/8686), not Service port 80.
    resources.networkPolicies.decluttarr = {
      metadata = {
        inherit namespace labels;
      };
      spec = {
        podSelector.matchLabels = labels;
        policyTypes = [
          "Ingress"
          "Egress"
        ];
        ingress = [ ];
        egress = [
          {
            to = [
              {
                namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "kube-system";
                podSelector.matchLabels."k8s-app" = "kube-dns";
              }
            ];
            ports = [
              {
                protocol = "UDP";
                port = 53;
              }
              {
                protocol = "TCP";
                port = 53;
              }
            ];
          }
          {
            to = [ { podSelector.matchLabels.app = "sonarr"; } ];
            ports = [
              {
                protocol = "TCP";
                port = 8989;
              }
            ];
          }
          {
            to = [ { podSelector.matchLabels.app = "radarr"; } ];
            ports = [
              {
                protocol = "TCP";
                port = 7878;
              }
            ];
          }
          {
            to = [ { podSelector.matchLabels.app = "lidarr"; } ];
            ports = [
              {
                protocol = "TCP";
                port = 8686;
              }
            ];
          }
        ];
      };
    };
  };
}
