{ ... }: {
  nixidy.envs.prod.apps.forgejo =
    {
      config,
      charts,
      cartographa,
      vars,
      ingressAnnotations,
      ...
    }:
    let
      name = "forgejo";
      domain = config.noosphere.domain;
      url = "forge.${domain}";
      namespace = "${name}";
      db-cluster-name = "pg-${name}";
      objectStoreName = "${name}-object-store";
      forgejo-admin-secret = "forgejo-admin-secret";
    in
    {
      # Its tile on the Glance Services page, drawn by the same template as
      # the cerberus Forgejo (apps/augur/glances), so the two sort together in
      # Platform instead of landing in two cards (glance-k8s renders its own).
      glance.tiles.forgejo-noosphere = {
        title = "Forgejo (Noosphere)";
        description = "Git forge in the cluster";
        category = "platform";
        icon = "di:forgejo";
        url = "https://${url}";
        checkUrl = "https://${url}/api/healthz";
      };

      imports = [
        ../../../_modules/templates/garage-object-store.nix
        ../../../_modules/templates/database-template.nix
      ];

      applications.${name} = {
        inherit namespace;
        createNamespace = true;

        sopsSecrets = [
          forgejo-admin-secret
        ];

        templates.garageObjectStore."${objectStoreName}" = {
          inherit namespace;
          # Migrated off the failing NFS-backed `garage` cluster onto the
          # operator-managed `garage-backup` cluster (its forgejo-backup bucket/key
          # are provisioned and the creds are reflected as
          # forgejo-backup-s3-secret-key).
          awsDefaultRegion = "backup";
          destinationPath = "s3://forgejo-backup/backups";
          endpointUrl = "http://garage-backup.garage-operator.svc.cluster.local:3900";
          S3Credentials = {
            accessKeyId = {
              name = "forgejo-backup-s3-secret-key";
              key = "MINIO_ACCESS_KEY_ID";
            };
            secretAccessKey = {
              name = "forgejo-backup-s3-secret-key";
              key = "MINIO_SECRET_ACCESS_KEY";
            };
          };
        };
        helm.releases.${name} = {
          chart = charts.forgejo-helm.forgejo;
          values = {
            image.tag = "17.0.3";
            replicaCount = 1; # TODO: Implement Redis / Valkey for high availability
            # HOM-77 PR 3b: platform (Never); chart 17.3.5 top-level value
            # reaches the Deployment (Recreate). Merge with CI idle.
            priorityClassName = "platform";
            # No requests before HOM-141: scoring counted forgejo as
            # 100m/200Mi. KRR 2026-12-13 (78 h of VictoriaMetrics, memory =
            # max + 15 %, CPU = p95): 348Mi / 50m -> 384Mi / 50m. No limits:
            # a git push or CI burst must not OOM-kill the forge. Runs on
            # terra today.
            resources.requests = {
              cpu = "50m";
              memory = "384Mi";
            };
            containerSecurityContext = {
              allowPrivilegeEscalation = false;
              capabilities = {
                drop = [ "all" ];
                #   # Add the SYS_CHROOT capability for root and rootless images if you intend to
                #   # run pods on nodes that use the container runtime cri-o. Otherwise, you will
                #   # get an error message from the SSH server that it is not possible to read from
                #   # the repository.
                #   # https://gitea.com/gitea/helm-chart/issues/161
                add = [ "SYS_CHROOT" ];
              };
              privileged = false;
              readOnlyRootFilesystem = true;
              runAsGroup = 1000;
              runAsNonRoot = true;
              runAsUser = 1000;
            };

            ingress = {
              enabled = true;
              className = "traefik";
              # No glance annotations: its Services tile is `glance.tiles` below,
              # so it sits next to Forgejo (Cerberus) in one card.
              annotations = ingressAnnotations {
                entrypoints = "web,websecure";
              };
              hosts = [
                {
                  host = url;
                  paths = [
                    {
                      path = "/";
                      pathType = "Prefix";
                      port = "http";
                    }
                  ];
                }
              ];

              tls = [
                {
                  secretName = "forgejo-tls";
                  hosts = [ url ];
                }
              ];
            };

            persistence = {
              enabled = true;
              storageClass = "longhorn";
              # Must stay RWO: the live PVC was bound RWO and accessModes is
              # immutable, so declaring RWX here can never reconcile -- it just
              # parks the forgejo app permanently OutOfSync. The deployment is
              # replicas=1 with strategy=Recreate, so RWX buys nothing. Switching
              # for real means recreating the PVC and moving the data.
              accessModes = [ "ReadWriteOnce" ];
            };

            service.ssh = {
              type = "LoadBalancer";
              port = 22;
              annotations = {
                # sharing key (same key on both Services you want to share an IP)
                "metallb.io/allow-shared-ip" = "noosphere";
                "metallb.io/loadBalancerIPs" = cartographa.vips.traefik;
              };
            };

            gitea = {
              additionalConfigSources = [ ];

              additionalConfigFromEnvs = [
                {
                  name = "FORGEJO__database__DB_TYPE";
                  value = "postgres";
                }

                {
                  name = "FORGEJO__database__HOST";
                  value = "${db-cluster-name}-rw:5432";
                }

                {
                  name = "FORGEJO__database__NAME";
                  valueFrom.secretKeyRef = {
                    name = "${db-cluster-name}-app";
                    key = "dbname";
                  };
                }

                {
                  name = "FORGEJO__database__USER";
                  valueFrom.secretKeyRef = {
                    name = "${db-cluster-name}-app";
                    key = "username";
                  };
                }

                {
                  name = "FORGEJO__database__PASSWD";
                  valueFrom.secretKeyRef = {
                    name = "${db-cluster-name}-app";
                    key = "password";
                  };
                }

                {
                  name = "FORGEJO__storage__MINIO_ACCESS_KEY_ID";
                  valueFrom.secretKeyRef = {
                    name = "forgejo-s3-secret-key";
                    key = "MINIO_ACCESS_KEY_ID";
                  };
                }

                {
                  name = "FORGEJO__storage__MINIO_SECRET_ACCESS_KEY";
                  valueFrom.secretKeyRef = {
                    name = "forgejo-s3-secret-key";
                    key = "MINIO_SECRET_ACCESS_KEY";
                  };
                }

                {
                  name = "FORGEJO__lfs__MINIO_ACCESS_KEY_ID";
                  valueFrom.secretKeyRef = {
                    name = "forgejo-s3-secret-key";
                    key = "MINIO_ACCESS_KEY_ID";
                  };
                }

                {
                  name = "FORGEJO__lfs__MINIO_SECRET_ACCESS_KEY";
                  valueFrom.secretKeyRef = {
                    name = "forgejo-s3-secret-key";
                    key = "MINIO_SECRET_ACCESS_KEY";
                  };
                }
              ];

              config = {
                APP_NAME = "Imperial Forge";
                database = {
                  DB_TYPE = "postgres";
                  HOST = "${db-cluster-name}-rw";
                };

                actions = {
                  # Default 3h: Forgejo cancels a task that keeps reporting progress
                  # but never ends, which is exactly what a long NixOS system build
                  # looks like from here -- phalanx and enginseer were cut off at 3h
                  # ("ctx: context deadline exceeded"). The large slots'
                  # runner ceiling (6h, modules/rites/forgejo-runner-ephemeral.nix)
                  # and the Machines workflow's `timeout-minutes` (5h) sit under
                  # this, so nothing kills a job before the workflow says it should.
                  ENDLESS_TASK_TIMEOUT = "6h";
                };

                storage = {
                  STORAGE_TYPE = "minio";
                  SERVE_DIRECT = false;
                  MINIO_ENDPOINT = "garage-s3-api.garage-operator.svc.cluster.local:3900";
                  MINIO_BUCKET = "forgejo";
                  MINIO_BUCKET_LOOKUP = "auto";
                  MINIO_LOCATION = "main";
                  MINIO_USE_SSL = false;
                  MINIO_INSECURE_SKIP_VERIFY = false;
                  MINIO_CHECKSUM_ALGORITHM = "default";
                };

                server = {
                  LFS_START_SERVER = true;
                };

                repository = {
                  # Count forks against a user's max_repo_creation (default:
                  # unlimited). It bounds the unrestricted Hermes account, whose
                  # cap tofunix sets (scriptorium/forge-noosphere.nix).
                  ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT = false;
                };

                lfs = {
                  STORAGE_TYPE = "minio";
                  SERVE_DIRECT = false;
                  MINIO_ENDPOINT = "garage-s3-api.garage-operator.svc.cluster.local:3900";
                  MINIO_BUCKET = "forgejo-lfs";
                  MINIO_BUCKET_LOOKUP = "auto";
                  MINIO_LOCATION = "main";
                  MINIO_USE_SSL = false;
                  MINIO_INSECURE_SKIP_VERIFY = false;
                  MINIO_CHECKSUM_ALGORITHM = "default";
                };

                oauth2 = {
                  # Prevent "token was already used" errors when multiple
                  # concurrent requests try to refresh the same token
                  INVALIDATE_REFRESH_TOKENS = false;
                };

                openid = { };

                # No open sign-up form (HOM-54): accounts come only from Pocket ID's first
                # sign-in (external registration), never from /user/sign_up.
                service = {
                  ALLOW_ONLY_EXTERNAL_REGISTRATION = true;
                  SHOW_REGISTRATION_BUTTON = false;
                };
              };

              admin.existingSecret = forgejo-admin-secret;

              # Authenticated VM scraping is deferred to HOM-137 PR 9.
              metrics.enabled = true;

              oauth = [
                {
                  name = "Pocket ID";
                  existingSecret = "forgejo-oidc";
                  autoDiscoverUrl = config.noosphere.sso.wellKnownUrl;
                  provider = "openidConnect";
                }
              ];
            };
          };
        };

        # HOM-138: never two instances on one node (the template has no affinity option).
        resources.clusters.${db-cluster-name}.spec = {
          affinity.podAntiAffinityType = "required";
          priorityClassName = "platform-critical"; # HOM-77: Forgejo is down without it
        };
        templates.cnpg-database-cluster.forgejo = {
          inherit namespace;
          overrideObjectStore = objectStoreName;
          # HOM-138: off Longhorn strict-local (2026-12-17).
          storageClass = "local-path-cnpg";

          cluster = {
            annotations = {
              "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
              "argocd.argoproj.io/sync-hook" = "PreSync";
            };

            spec = {
              # HOM-225: 18.1 carried 18 Critical CVEs (Trivy), 18.7 none (scan
              # 2026-12-17). A minor update: same data directory, CNPG rolls it in place.
              imageName = "ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie@sha256:219bfbb7aba55a5bb19af7e4969aed6c8c88d1b6e86439a38df66ff3ce84fdcd";
              storage.size = "5Gi";
              # Raised from 5Gi to match the PVCs after the 2026-07-31 incident: WAL
              # archiving to the dead `garage` cluster failed long enough to fill the
              # 5Gi WAL volumes, blocking PostgreSQL startup. The PVCs were expanded
              # to 10Gi out of band, so the spec has to say 10Gi or it reads as drift.
              walStorage.size = "10Gi";
              plugins = [
                {
                  isWALArchiver = true;
                  parameters.barmanObjectName = objectStoreName;
                }
              ];

              # The whole database is ~46 MB; postgres' working set peaked at
              # 194 Mi over 14 days (RSS 70 Mi). The 1GB default only forced a
              # 1Gi+ memory request on every node (CNPG's webhook wants request
              # >= shared_buffers). The other two are the template defaults,
              # restated because setting the attrset replaces them.
              postgresql.parameters = {
                shared_buffers = "256MB";
                max_connections = "200";
                log_statement = "ddl";
              };

              # Same treatment as pg-ncps-rev1 (see the ncps app for the 2026-11-30
              # incident; HOM-52). pg-forgejo-12 on luna restarted in the same
              # window (postgres terminated 10:37:33Z). BestEffort, the instances
              # had cgroup weight 1 and stalled up to 23% on CPU pressure.
              # - requests: 14-day CPU p95 0.036, max 0.058 per instance. 100m is
              #   for weight under contention. Memory 384Mi covers shared_buffers
              #   plus backends; the 1Gi limit is far above anything observed and
              #   bounds a runaway query rather than the node.
              # - liveness ~60 s, smartShutdownTimeout 10 s (Forgejo pools its
              #   connections too), failoverDelay 30 s, switchover on rolling
              #   updates. A shared_buffers change is not one of CNPG's
              #   hot-standby-sensitive parameters (pkg/management/postgres/
              #   probes.go), so it rolls replicas first, then switches over.
              resources = {
                requests = {
                  cpu = "100m";
                  memory = "384Mi";
                };
                limits.memory = "1Gi";
              };
              failoverDelay = 30;
              smartShutdownTimeout = 10;
              primaryUpdateMethod = "switchover";
              probes.liveness = {
                periodSeconds = 10;
                timeoutSeconds = 10;
                failureThreshold = 6;
              };
            };
          };

          # Forgejo uses the default database created with the cluster
          databases = [ ];

          backups = {
            scheduledBackups = [
              {
                metadata.namespace = namespace;
                spec = {
                  schedule = "0 2 0 * * *"; # Backup at 2AM every night
                  backupOwnerReference = "self";
                  immediate = true;
                };
              }
            ];

            onDemandBackups = [
              {
                spec = { };
              }
            ];
          };
        };
      };

      # Named `forgejo-backup` rather than `forgejo`: the garage-main cluster
      # already owns a `forgejo` bucket/key pair (Gitea attachments + LFS) in
      # this same namespace, and its secret is `forgejo-s3-secret-key`.
      garage.keys.forgejo-backup = {
        cluster = "backup";
        accessKeyId = "GKbb4d896780d8bac130aff5a1";
        secret.namespace = "forgejo";
      };

      garage.keys.forgejo = {
        cluster = "main";
        buckets = [
          "forgejo"
          "forgejo-lfs"
        ];
        accessKeyId = "GKe9a939a7a1d99bd05f8f2b51";
        secret.namespace = "forgejo";
      };
    };
}
