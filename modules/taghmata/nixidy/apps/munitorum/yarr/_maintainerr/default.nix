# Maintainerr (HOM-152): rule-based cleanup of unwatched Plex media, through
# Radarr and Sonarr. docs/manual.md "Maintainerr (HOM-152)".
#
# It can delete media, and it has no login of its own: every /api route
# answers whoever reaches the port, including the one that downloads the
# database with all stored keys. So Pocket ID is in front of the whole host,
# and the NetworkPolicy below admits only Traefik.
#
# Rules and connections (Plex, Radarr, Sonarr, Seerr) are entered in its UI
# and live in its SQLite database; it reads none of them from the environment
# or a file. A fresh install has no rules, so its scheduled jobs find nothing
# to act on.
{
  yarr,
  config,
  lib,
  ...
}:
let
  inherit (yarr) namespace;
  port = 6246;
  labels = {
    app = "maintainerr";
  };
in
{
  applications.maintainerr = {
    # SQLite: a ReadWriteOnce Longhorn volume, never the NFS-backed RWX share.
    resources.persistentVolumeClaims.maintainerr-data = {
      metadata = {
        inherit namespace;
        annotations = {
          "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
          "argocd.argoproj.io/sync-wave" = "0";
        };
      };

      spec = {
        accessModes = [ "ReadWriteOnce" ];
        storageClassName = "longhorn";
        # Database, logs, a copy of the web UI (18 MB) and overlay originals.
        resources.requests.storage = "2Gi";
      };
    };

    resources.deployments.maintainerr = {
      metadata = {
        inherit namespace labels;
      };

      spec = {
        selector.matchLabels = labels;
        # Two pods must never hold the database at once.
        strategy.type = "Recreate";

        template = {
          metadata = { inherit labels; };

          spec = {
            priorityClassName = "best-effort-apps";
            automountServiceAccountToken = false;
            securityContext = {
              runAsNonRoot = true;
              # The image's user is the name `node`, which runAsNonRoot can't check.
              runAsUser = 1000;
              runAsGroup = 1000;
              fsGroup = 1000;
              fsGroupChangePolicy = "OnRootMismatch";
              seccompProfile.type = "RuntimeDefault";
            };

            volumes = [
              {
                name = "data";
                persistentVolumeClaim.claimName = "maintainerr-data";
              }
            ];

            containers = [
              {
                name = "maintainerr";
                image = "ghcr.io/maintainerr/maintainerr:3.35.0@sha256:3be85bcfa3512249f4f461f23d7650315a62f846ef5d3ed356b2aaeefc84460e";

                env = [
                  {
                    # Weekly usage report to telemetry.maintainerr.info, on by default.
                    name = "TELEMETRY";
                    value = "off";
                  }
                ];

                ports = [
                  {
                    name = "http";
                    containerPort = port;
                    protocol = "TCP";
                  }
                ];

                # It writes only to /opt/data (DATA_DIR).
                securityContext = {
                  allowPrivilegeEscalation = false;
                  readOnlyRootFilesystem = true;
                  capabilities.drop = [ "ALL" ];
                };

                volumeMounts = [
                  {
                    name = "data";
                    mountPath = "/opt/data";
                  }
                ];

                readinessProbe = {
                  httpGet = {
                    path = "/api/health/ready";
                    port = "http";
                  };
                  periodSeconds = 10;
                  timeoutSeconds = 5;
                };
                livenessProbe = {
                  httpGet = {
                    path = "/api/health/live";
                    port = "http";
                  };
                  initialDelaySeconds = 60;
                  periodSeconds = 30;
                  timeoutSeconds = 5;
                };

                # Upstream gives no numbers. Idle with an empty database under
                # podman: 160-185 MiB. Rule runs over the library will add to
                # that. With a 1 GiB limit Node caps its heap at 536 MiB, so
                # the limit leaves room for native memory (image rendering).
                resources = {
                  requests = {
                    cpu = "25m";
                    memory = "256Mi";
                  };
                  limits.memory = "1Gi";
                };
              }
            ];
          };
        };
      };
    };

    resources.services.maintainerr = {
      metadata = { inherit namespace; };

      spec = {
        type = "ClusterIP";
        selector = labels;
        ports = [
          {
            name = "http";
            protocol = "TCP";
            port = 80;
            targetPort = "http";
          }
        ];
      };
    };

    # Only Traefik, where Pocket ID is checked, reaches the port. Egress stays
    # open (Plex, plex.tv, the arr apps, TMDB). Kubelet probes come from the
    # node, which Calico lets through, as for pocket-id's policy.
    resources.networkPolicies.maintainerr = {
      metadata = { inherit namespace; };

      spec = {
        podSelector.matchLabels = labels;
        policyTypes = [ "Ingress" ];
        ingress = [
          {
            from = [
              {
                namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "kube-system";
                podSelector.matchLabels."app.kubernetes.io/name" = "rke2-traefik";
              }
            ];
            ports = [
              {
                protocol = "TCP";
                inherit port;
              }
            ];
          }
        ];
      };
    };

    # `sso.groups` below also makes the Middleware yarr/sso-admin, which the
    # bazarr application already ships. Two ArgoCD applications must not own
    # one object, so this one only refers to it. If it ever goes missing,
    # Traefik refuses the route rather than serving it without the login.
    resources.middlewares = lib.mkForce { };

    ingresses.maintainerr-ip-root = {
      inherit namespace;
      host = "maintainerr.${config.noosphere.domain}";
      service = "maintainerr";
      port = 80;
      tlsSecret = "maintainerr-tls";
      sso.groups = [ "admin" ];
      protect = true;
      glance = {
        name = "Maintainerr";
        icon = "di:maintainerr";
        description = "Unwatched media cleanup";
        id = "maintainerr";
        parent = "maintainerr";
        category = "yarr";
      };
    };
  };
}
