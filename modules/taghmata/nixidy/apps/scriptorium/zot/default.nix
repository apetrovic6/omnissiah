# HOM-121: Zot (project-zot/zot) as a TRIAL registry next to Harbor. One Go
# binary, no database. Nothing here changes Harbor, the RKE2 registries or CI.
#
# nixhelm has no zot chart, so this follows the raw-resource pattern of
# apps/lexicanum/searxng: a Deployment, Service and PVC plus the `ingresses`
# helper (Traefik + cert-manager). The full nonroot image carries the ui, search,
# sync and metrics extensions; the config below turns on sync (on-demand pull
# through for docker.io and ghcr.io) and metrics, and locks auth to one htpasswd
# push user (`ci`, the `zot-push-auth` SopsSecret from reliquary/zot). Anonymous
# access is off: there is no anonymousPolicy anywhere.
{ ... }: {
  nixidy.envs.prod.apps.zot =
    { config, ... }:
    let
      namespace = "zot";
      domain = config.noosphere.domain;
      labels = {
        app = "zot";
      };
      pushAuth = "zot-push-auth";
      # The nonroot image runs as this uid; fsGroup makes the PVC writable by it.
      uid = 65532;

      zotConfig = {
        distSpecVersion = "1.1.1";
        storage.rootDirectory = "/var/lib/registry";
        http = {
          address = "0.0.0.0";
          port = "5000";
          # Let `docker push` store Docker-format images.
          compat = [ "docker2s2" ];
          auth.htpasswd.path = "/etc/zot-auth/htpasswd";
          # Two users, full access; no anonymousPolicy => anonymous denied,
          # and no defaultPolicy => any other authenticated user denied too.
          accessControl.repositories."**" = {
            policies = [
              {
                users = [
                  "ci"
                  "manjo"
                ];
                actions = [
                  "read"
                  "create"
                  "update"
                  "delete"
                ];
              }
            ];
          };
        };
        log.level = "info";
        extensions = {
          metrics = {
            enable = true;
            prometheus.path = "/metrics";
          };
          search.enable = true;
          ui.enable = true;
          # On-demand pull-through cache. No credentialsFile: public upstream
          # images only (docker.io is rate-limited anonymously). The destination
          # prefixes keep the two upstreams apart; a later RKE2 mirror step would
          # point docker.io at zot.${domain}/docker.io and ghcr.io at /ghcr.io.
          sync = {
            enable = true;
            registries = [
              {
                urls = [ "https://index.docker.io" ];
                onDemand = true;
                tlsVerify = true;
                maxRetries = 3;
                retryDelay = "15m";
                content = [
                  {
                    prefix = "**";
                    destination = "/docker.io";
                  }
                ];
              }
              {
                urls = [ "https://ghcr.io" ];
                onDemand = true;
                tlsVerify = true;
                maxRetries = 3;
                retryDelay = "15m";
                content = [
                  {
                    prefix = "**";
                    destination = "/ghcr.io";
                  }
                ];
              }
            ];
          };
        };
      };
    in
    {
      applications.zot = {
        inherit namespace;
        createNamespace = true;

        # The htpasswd push credential, minted by reliquary/zot (`clan vars
        # generate terra --generator zot-push-auth`). Only the htpasswd key is
        # mounted into the pod; username/password stay in the Secret for the owner.
        sopsSecrets = [ pushAuth ];

        resources.persistentVolumeClaims.zot-pvc = {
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
            resources.requests.storage = "20Gi";
          };
        };

        resources.configMaps.zot-config = {
          metadata = {
            inherit namespace labels;
          };
          data."config.json" = builtins.toJSON zotConfig;
        };

        resources.deployments.zot = {
          metadata = {
            inherit namespace labels;
          };
          spec = {
            replicas = 1;
            # ReadWriteOnce PVC: a rolling update deadlocks (new pod waits for the
            # volume the old pod holds). Same reason as searxng.
            strategy.type = "Recreate";
            selector.matchLabels = labels;
            template = {
              metadata = { inherit labels; };
              spec = {
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = uid;
                  runAsGroup = uid;
                  fsGroup = uid;
                  seccompProfile.type = "RuntimeDefault";
                };
                volumes = [
                  {
                    name = "config";
                    configMap.name = "zot-config";
                  }
                  {
                    name = "auth";
                    secret = {
                      secretName = pushAuth;
                      items = [
                        {
                          key = "htpasswd";
                          path = "htpasswd";
                        }
                      ];
                      defaultMode = 292; # 0444
                    };
                  }
                  {
                    name = "data";
                    persistentVolumeClaim.claimName = "zot-pvc";
                  }
                  {
                    name = "tmp";
                    emptyDir = { };
                  }
                ];
                containers = [
                  {
                    name = "zot";
                    image = "ghcr.io/project-zot/zot-linux-amd64:v2.1.24-nonroot@sha256:5c28eb570d00ed949e740bc4cfde4ee596e65f88322c8027d115fdc8179a0635";
                    ports = [
                      {
                        name = "http";
                        containerPort = 5000;
                      }
                    ];
                    volumeMounts = [
                      {
                        name = "config";
                        mountPath = "/etc/zot";
                        readOnly = true;
                      }
                      {
                        name = "auth";
                        mountPath = "/etc/zot-auth";
                        readOnly = true;
                      }
                      {
                        name = "data";
                        mountPath = "/var/lib/registry";
                      }
                      {
                        name = "tmp";
                        mountPath = "/tmp";
                      }
                    ];
                    resources = {
                      requests = {
                        cpu = "50m";
                        memory = "128Mi";
                      };
                      limits = {
                        cpu = "1";
                        memory = "512Mi";
                      };
                    };
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      capabilities.drop = [ "ALL" ];
                    };
                    # /livez, /readyz, /startupz are registered before auth, so
                    # they answer without credentials (unlike /v2/, which 401s).
                    startupProbe = {
                      httpGet = {
                        path = "/startupz";
                        port = "http";
                      };
                      periodSeconds = 5;
                      failureThreshold = 30;
                    };
                    readinessProbe = {
                      httpGet = {
                        path = "/readyz";
                        port = "http";
                      };
                      periodSeconds = 10;
                      timeoutSeconds = 3;
                    };
                    livenessProbe = {
                      httpGet = {
                        path = "/livez";
                        port = "http";
                      };
                      periodSeconds = 20;
                      timeoutSeconds = 3;
                    };
                  }
                ];
              };
            };
          };
        };

        resources.services.zot = {
          metadata = {
            inherit namespace labels;
          };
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

        ingresses.zot-ip-root = {
          inherit namespace;
          host = "zot.${domain}";
          service = "zot";
          port = 80;
          tlsSecret = "zot-tls";
          protect = true;
          glance = {
            name = "Zot";
            icon = "di:docker";
            description = "OCI registry trial (next to Harbor)";
            id = "zot";
            parent = "zot";
            category = "platform";
          };
        };
      };
    };
}
