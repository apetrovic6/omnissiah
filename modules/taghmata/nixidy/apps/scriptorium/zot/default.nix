# HOM-121: Zot (project-zot/zot), the cluster's registry: the pull-through cache
# the nodes use after Spegel (rke2/rke2-registry-cache.nix), the homelab/ images,
# and the rust-app-template products' images (../../../../_products.nix).
# One Go binary, no database.
#
# nixhelm has no zot chart, so this follows the raw-resource pattern of
# apps/lexicanum/searxng: a Deployment and Service plus the `ingresses` helper
# (Traefik + cert-manager). OCI content lives in Garage. The full nonroot image
# carries the UI, search, sync and metrics extensions. Pull-through for docker.io
# and ghcr.io is on-demand; anonymous reads are limited to the repositories
# listed below.
{ lib, ... }: {
  nixidy.envs.prod.apps.zot =
    { config, vars, ... }:
    let
      # Each product pushes to `<name>/**` as its own user `<name>-ci`, minted by
      # reliquary/zot (zot-product-<name>).
      products = import ../../../../_products.nix;
      # Top-level prefixes zot uses for itself: a product of the same name would
      # get push rights there.
      reservedPrefixes = [
        "homelab"
        "docker.io"
        "ghcr.io"
      ];
      namespace = "zot";
      domain = config.noosphere.domain;
      labels = {
        app = "zot";
      };
      pushAuth = "zot-push-auth";
      # The one htpasswd zot reads: every holder's lines, joined by
      # reliquary/zot's combiner.
      zotAuth = "zot-auth";
      s3Secret = "zot-s3-secret-key";
      # Keep the new pod paired with its S3 config during cutover and rollback.
      configMap = "zot-s3-config";
      rootDirectory = "/var/lib/registry";
      tmpDirectory = "/tmp";
      # fsGroup makes the emptyDirs writable to the nonroot image.
      uid = 65532;

      zotConfig = {
        distSpecVersion = "1.1.1";
        storage = {
          inherit rootDirectory;
          remoteCache = false; # Local BoltDB search metadata is rebuilt from S3 on startup.
          # S3 dedupe leaves placeholders that depend on the blob cache. Keep
          # objects self-contained so a pod replacement can discard local state.
          dedupe = false;
          gc = true;
          # No `retention` yet: old product tags stay. In v2.1.24
          # `retention.dryRun = true` stops ALL garbage collection, in every
          # repository, for as long as it is set (pkg/storage/gc/gc.go), so a
          # retention policy comes as its own time-boxed step (docs/manual.md
          # "Zot push users", Retention).
          storageDriver = {
            name = "s3";
            region = "main";
            regionendpoint = "http://garage-main.garage-operator.svc.cluster.local:3900";
            bucket = "zot";
            secure = false;
            forcepathstyle = true;
          };
        };
        http = {
          address = "0.0.0.0";
          port = "5000";
          # Let `docker push` store Docker-format images.
          compat = [ "docker2s2" ];
          auth.htpasswd.path = "/etc/zot-auth/htpasswd";
          # Two owners (ci, manjo) with full access; no anonymousPolicy =>
          # anonymous denied, and no defaultPolicy => any other authenticated
          # user (a product's `<name>-ci`) denied too, except on its own prefix.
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
              # The DAViCal server image (modules/taghmata/nixidy/apps/cogitator/davical):
              # upstream's public binaries and a CA bundle, no secrets (those come
              # from Kubernetes Secrets), so the kubelet pulls it anonymously too.
              "homelab/davical-go" = {
                policies = owners;
                anonymousPolicy = [ "read" ];
              };
              # The pull-through cache the nodes use after Spegel
              # (rke2/rke2-registry-cache.nix, HOM-121): public upstream
              # images only, so containerd reads them anonymously. A read of a
              # missing image makes zot fetch it from the upstream (sync
              # onDemand below); zot is LAN-only.
              "docker.io/**" = {
                policies = owners;
                anonymousPolicy = [ "read" ];
              };
              "ghcr.io/**" = {
                policies = owners;
                anonymousPolicy = [ "read" ];
              };
              # The CNPG Backup pruner (apps/enginarium/cloudnative-pg): one
              # static binary from services/cnpg-backup-pruner, no secrets.
              "homelab/cnpg-backup-pruner" = {
                policies = owners;
                anonymousPolicy = [ "read" ];
              };
              # The CNPG restore test (apps/datavault/restore-tests): one static
              # binary from services/cnpg-restore-test, no secrets.
              "homelab/cnpg-restore-test" = {
                policies = owners;
                anonymousPolicy = [ "read" ];
              };
              # Grafana's VictoriaLogs plugin init image (apps/augur/grafana,
              # services/grafana-victorialogs-plugin): the public signed upstream
              # plugin and a static busybox, no secrets.
              "homelab/grafana-victorialogs-plugin" = {
                policies = owners;
                anonymousPolicy = [ "read" ];
              };
            }
            # The products (../../../../_products.nix): `<name>-ci` may push to
            # `<name>/**` and nowhere else, because `**` lists only ci and
            # manjo. No delete: retention prunes. A
            # `public` product is read anonymously, so the kubelet needs no
            # pull secret.
            // lib.mapAttrs' (
              name: product:
              assert lib.assertMsg (
                !(builtins.elem name reservedPrefixes)
              ) "zot: product '${name}' is a repository prefix zot already uses for itself";
              lib.nameValuePair "${name}/**" (
                {
                  policies = owners ++ [
                    {
                      users = [ "${name}-ci" ];
                      actions = [
                        "read"
                        "create"
                        "update"
                      ];
                    }
                  ];
                }
                // lib.optionalAttrs (product.public or false) { anonymousPolicy = [ "read" ]; }
              )
            ) products;
        };
        log.level = "info";
        extensions = {
          metrics = {
            enable = true;
            prometheus.path = "/metrics";
          };
          # Zot v2.1.24 rejects embedded CVE scanning with any remote store.
          # Keep search for the UI, but omit search.cve (and the Trivy cache).
          search.enable = true;
          ui.enable = true;
          # On-demand pull-through cache. No credentialsFile: public upstream
          # images only (docker.io is rate-limited anonymously). The destination
          # prefixes keep the two upstreams apart; a later RKE2 mirror step would
          # point docker.io at zot.${domain}/docker.io and ghcr.io at /ghcr.io.
          sync = {
            enable = true;
            # Remote stores require writable local staging for upstream images.
            downloadDir = "${tmpDirectory}/zot-sync";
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
      garage.keys.zot = {
        cluster = "main";
        owner = false;
        importKey = false;
        # Recorded after the first apply: renders the permanent deletion fence.
        accessKeyId = "GKf9d3016ca5bce5540c5363c8";
        secret.namespace = namespace;
      };

      applications.zot = {
        inherit namespace;
        createNamespace = true;

        # The logins, minted by reliquary/zot (docs/manual.md "Zot push
        # users"). The pod mounts only zot-auth's `htpasswd`: ci, manjo and
        # every product's `<name>-ci`. zot-push-auth stays for the owner to
        # read ci's and manjo's username/password. Never
        # `clan vars generate --generator zot-push-auth`: with --generator clan
        # runs that generator and rotates both, even without --regenerate.
        sopsSecrets = [
          pushAuth
          zotAuth
        ];

        resources.configMaps.${configMap} = {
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
            # A rolling update would let two writers with independent metadata
            # DBs mutate the same S3 store.
            strategy.type = "Recreate";
            selector.matchLabels = labels;
            template = {
              metadata = {
                inherit labels;
                # zot reads its config once at start: a changed config (a new
                # product's rules, say) restarts it. Recreate, so the pull
                # cache is gone for a few seconds; containerd falls back to
                # the upstream meanwhile.
                annotations."checksum/config" = builtins.hashString "sha256" (builtins.toJSON zotConfig);
                # Likewise a new htpasswd: the sops-encrypted var changes
                # exactly when the combiner runs (a product added, removed or
                # rotated), as with obsidian's checksum/couchdb-admin.
                annotations."checksum/htpasswd" = builtins.hashFile "sha256" (vars.shared zotAuth zotAuth);
              };
              spec = {
                # HOM-77 PR 3b: platform (Never); Recreate roll (~seconds).
                priorityClassName = "platform";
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
                    configMap.name = configMap;
                  }
                  {
                    name = "auth";
                    secret = {
                      secretName = zotAuth;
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
                    # Rebuilt BoltDB metadata, not OCI content.
                    emptyDir.sizeLimit = "2Gi";
                  }
                  {
                    name = "tmp";
                    # Size for images staged concurrently by pull-through sync.
                    emptyDir.sizeLimit = "10Gi";
                  }
                ];
                containers = [
                  {
                    name = "zot";
                    image = "ghcr.io/project-zot/zot-linux-amd64:v2.1.24-nonroot@sha256:5c28eb570d00ed949e740bc4cfde4ee596e65f88322c8027d115fdc8179a0635";
                    env = [
                      {
                        name = "AWS_ACCESS_KEY_ID";
                        valueFrom.secretKeyRef = {
                          name = s3Secret;
                          key = "MINIO_ACCESS_KEY_ID";
                        };
                      }
                      {
                        name = "AWS_SECRET_ACCESS_KEY";
                        valueFrom.secretKeyRef = {
                          name = s3Secret;
                          key = "MINIO_SECRET_ACCESS_KEY";
                        };
                      }
                    ];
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
                        mountPath = rootDirectory;
                      }
                      {
                        name = "tmp";
                        mountPath = tmpDirectory;
                      }
                    ];
                    resources = {
                      requests = {
                        cpu = "50m";
                        memory = "256Mi";
                      };
                      limits = {
                        cpu = "1";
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
          auth.native = "Zot's htpasswd for push; anonymous pulls of the public repositories are deliberate (above)";
          protect = true;
          glance = {
            name = "Zot";
            # Zot's own logo (white disc), pinned to the deployed version.
            icon = "https://zotregistry.dev/v2.1.24/assets/images/logo.svg";
            description = "OCI registry";
            id = "zot";
            parent = "zot";
            category = "platform";
          };
        };
      };
    };
}
