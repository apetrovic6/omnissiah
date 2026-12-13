# HOM-121: Zot (project-zot/zot) as a TRIAL registry next to Harbor. One Go
# binary, no database. Nothing here changes Harbor, the RKE2 registries or CI.
#
# nixhelm has no zot chart, so this follows the raw-resource pattern of
# apps/lexicanum/searxng: a Deployment, Service and PVC plus the `ingresses`
# helper (Traefik + cert-manager). The full nonroot image carries the ui, search,
# sync and metrics extensions; the config below turns on sync (on-demand pull
# through for docker.io and ghcr.io) and metrics, and locks auth to one htpasswd
# push user (`ci`, the `zot-push-auth` SopsSecret from reliquary/zot). Anonymous
# access is off: there is no anonymousPolicy anywhere. The search extension
# runs CVE scans with an embedded Trivy (see extensions.search below).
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
          # Zot applies the most specific matching pattern, so a repository
          # with its own entry repeats the push policy.
          accessControl.repositories =
            let
              owners = [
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
            in
            {
              "**".policies = owners;
              # The NAS backup container (modules/rites/borg-nas.nix): public
              # code and no secrets inside (keys come from mounted folders), so
              # the NAS pulls it anonymously instead of storing a login.
              "homelab/borg-nas" = {
                policies = owners;
                anonymousPolicy = [ "read" ];
              };
              # The FigCraft server image (modules/taghmata/nixidy/apps/cogitator/figcraft):
              # public upstream binary only, so the kubelet pulls it anonymously
              # instead of storing a login on every node. Zot is LAN-only.
              "homelab/figcraft-server" = {
                policies = owners;
                anonymousPolicy = [ "read" ];
              };
            };
        };
        log.level = "info";
        extensions = {
          metrics = {
            enable = true;
            prometheus.path = "/metrics";
          };
          # Zot scans the images it stores (own pushes + pull-through cache) with
          # an embedded Trivy; the DB is downloaded from ghcr.io into the storage
          # volume ({rootDirectory}/_trivy, i.e. the PVC) and refreshed every 24h;
          # the scanner gets no write credentials anywhere (HOM-101 supply-chain
          # note: the DB repository is the only new trust edge). Keys confirmed
          # against zot v2.1.24 pkg/extensions/config/config.go and
          # zotregistry.dev/v2.1.24 docs (CVE scanning article).
          #
          # The DB references are digest-PINNED per HOM-101 (owner decision
          # 2026-12-11): zot parses them with go-containerregistry's
          # name.ParseReference (pkg/extensions/search/cve/trivy/scanner.go),
          # which accepts tag+digest, so zot pulls exactly these manifests.
          # updateInterval stays: it re-pulls the same pinned digest (harmless).
          # A pinned DB goes stale between bumps, so bump at least weekly.
          # Bump procedure (record tag + digest):
          #   nix shell nixpkgs#skopeo --command bash -c '
          #     skopeo inspect --no-creds --raw docker://ghcr.io/aquasecurity/trivy-db:2 | sha256sum; \
          #     skopeo inspect --no-creds --raw docker://ghcr.io/aquasecurity/trivy-java-db:1 | sha256sum'
          # (plain `skopeo inspect` fails on the trivy artifact media type; the
          # sha256 of the --raw manifest IS the digest; the built-in annotation
          # org.opencontainers.image.created gives the build date.)
          search = {
            enable = true;
            cve = {
              updateInterval = "24h";
              trivy = {
                # built 2026-12-11T14:07:35Z
                dbRepository = "ghcr.io/aquasecurity/trivy-db:2@sha256:8d4243f081f0847886cb05c3d12b7e80a730890b4cb91a989e6774d4ccd4f155";
                # built 2026-12-11T01:02:30Z
                javadbRepository = "ghcr.io/aquasecurity/trivy-java-db:1@sha256:c1307baff9c7e001cee24c3e0cc4f545968a56a914582c6e6a1cab0eab72a3c8";
              };
            };
          };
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
                    # Trivy downloads the DB here before moving it under the PVC
                    # and unpacks large image layers here; keep it bounded but
                    # roomy (emptyDir sizeLimit, node ephemeral storage).
                    emptyDir.sizeLimit = "2Gi";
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
                        # The Trivy DB (~1 GB incl. Java DB) is loaded in memory
                        # during scans; keep a floor above the idle footprint so
                        # the pod doesn't sit close to eviction pressure.
                        memory = "256Mi";
                      };
                      limits = {
                        cpu = "1";
                        # 1Gi headroom for in-memory Trivy DB during scans
                        # (CVE scanning, HOM-121).
                        memory = "1Gi";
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
            # Zot's own logo (white disc), pinned to the deployed version.
            icon = "https://zotregistry.dev/v2.1.24/assets/images/logo.svg";
            description = "OCI registry trial (next to Harbor)";
            id = "zot";
            parent = "zot";
            category = "platform";
          };
        };
      };
    };
}
