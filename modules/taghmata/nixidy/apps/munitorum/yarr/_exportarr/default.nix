# Exportarr (HOM-268): Prometheus metrics for the yarr *arr stack, one small
# Deployment per app instead of sidecars — a sidecar would roll the app pods
# (Bazarr/SABnzbd use Recreate) and tie their lifecycles to the exporter.
#
# Exportarr v2.3.0, pinned by digest (a multi-arch index, linux/amd64+arm64).
# One instance per app: args select the collector. ENABLE_ADDITIONAL_METRICS
# stays off (the default): the per-series/artist fan-out is what costs RAM and
# API calls, and none of the alert metrics need it.
#
# v2.3.0 serves /metrics with promhttp.HandlerOpts{} (HTTPErrorOnError): when
# the app is unreachable a collector emits an InvalidMetric and the whole
# scrape returns 500, so up==0 covers the exporter AND the app. The
# vm-exportarr rules (_custom-rules.nix) rely on this; a v3 bump changes it
# (200 plus per-collector error gauges) and needs them revisited.
#
# Bazarr is deliberately not exported: its API key is in no Secret (it lives
# only in its config.yaml); docs/manual.md "Exportarr alerts (HOM-268)" says
# what adding it takes.
#
# The arr-api-keys Secret is owned by recyclarr; these pods only reference it
# and roll on its checksum, like the apps themselves.
{
  yarr,
  lib,
  ...
}:
let
  inherit (yarr) namespace;

  image = "ghcr.io/onedr0p/exportarr:v2.3.0@sha256:af535d94061cf97a52e1661945ffba78c03f9443eae7c0da1a80a5a4be56b520";

  apps = [
    "sonarr"
    "radarr"
    "lidarr"
    "prowlarr"
    "sabnzbd"
  ];

  labels = name: {
    app = "exportarr-${name}";
    "app.kubernetes.io/name" = "exportarr";
    "app.kubernetes.io/component" = name;
  };

  deployment = name: {
    name = "exportarr-${name}";
    value = {
      metadata = {
        inherit namespace;
        labels = labels name;
      };
      spec = {
        replicas = 1;
        selector.matchLabels.app = "exportarr-${name}";
        template = {
          metadata = {
            labels = labels name;
            annotations."checksum/arr-api-keys" = yarr.apiKeysChecksum;
          };
          spec = {
            # HOM-77 PR 3a: best-effort-apps — the exporters are expendable
            # monitoring, evicted first under node pressure (HOM-268).
            priorityClassName = "best-effort-apps";
            automountServiceAccountToken = false;
            securityContext = {
              runAsNonRoot = true;
              # The image's user is the name "nonroot", which the kubelet can't verify; this is its uid.
              runAsUser = 65532;
              runAsGroup = 65532;
              seccompProfile.type = "RuntimeDefault";
            };
            containers = [
              {
                name = "exportarr";
                inherit image;
                imagePullPolicy = "IfNotPresent";
                args = [ name ];
                env = [
                  {
                    name = "URL";
                    # Every app's Service listens on 80 (_arr.nix, _sabnzbd).
                    value = "http://${name}.yarr.svc:80";
                  }
                  {
                    name = "API_KEY";
                    valueFrom.secretKeyRef = {
                      name = "arr-api-keys";
                      key = "${lib.toUpper name}_API_KEY";
                    };
                  }
                  {
                    name = "PORT";
                    value = "9707";
                  }
                  {
                    name = "INTERFACE";
                    value = "0.0.0.0";
                  }
                  {
                    # Below the 128Mi limit so Go GC stays ahead of the decode
                    # spike (exportarr README, "Scrape performance and sizing").
                    name = "GOMEMLIMIT";
                    value = "100MiB";
                  }
                ];
                ports = [
                  {
                    name = "metrics";
                    containerPort = 9707;
                  }
                ];
                # A Go exporter decoding one app's API payloads: keep the
                # request small, bound memory only (HOM-52 style).
                resources = {
                  requests = {
                    cpu = "10m";
                    memory = "32Mi";
                  };
                  limits.memory = "128Mi";
                };
                securityContext = {
                  allowPrivilegeEscalation = false;
                  readOnlyRootFilesystem = true;
                  capabilities.drop = [ "ALL" ];
                };
                readinessProbe = {
                  httpGet = {
                    path = "/healthz";
                    port = "metrics";
                  };
                  periodSeconds = 30;
                };
                livenessProbe = {
                  httpGet = {
                    path = "/healthz";
                    port = "metrics";
                  };
                  periodSeconds = 30;
                };
              }
            ];
          };
        };
      };
    };
  };

  service = name: {
    name = "exportarr-${name}";
    value = {
      metadata = {
        inherit namespace;
        labels = labels name;
      };
      spec = {
        type = "ClusterIP";
        selector.app = "exportarr-${name}";
        ports = [
          {
            name = "metrics";
            protocol = "TCP";
            port = 9707;
            targetPort = 9707;
          }
        ];
      };
    };
  };
in
{
  applications.exportarr = {
    resources.deployments = builtins.listToAttrs (map deployment apps);
    resources.services = builtins.listToAttrs (map service apps);
  };
}
