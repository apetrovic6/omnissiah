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
      forgejo-keycloak-oauth-secret = "forgejo-keycloak-oauth-secret";
    in
    {
      imports = [
        ../../../_modules/templates/garage-object-store.nix
        ../../../_modules/templates/database-template.nix
      ];

      applications.${name} = {
        inherit namespace;
        createNamespace = true;

        sopsSecrets = [
          forgejo-admin-secret
          forgejo-keycloak-oauth-secret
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
            replicaCount = 1; # TODO: Implement Redis / Valkey for high availability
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
              annotations = ingressAnnotations {
                entrypoints = "web,websecure";
                glance = {
                  name = "Forgejo";
                  icon = "di:forgejo";
                  url = "https://${url}";
                  description = "Git Forge";
                  id = name;
                  parent = name;
                  category = "gitops";
                };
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
                  # ("ctx: context deadline exceeded"). The runner's own ceiling
                  # (6h, modules/rites/forgejo-runner.nix) and the Machines
                  # workflow's `timeout-minutes` (5h) sit under this, so nothing
                  # kills a job before the workflow says it should.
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
              };

              admin.existingSecret = forgejo-admin-secret;

              metrics = {
                enabled = true;
                serviceMonitor.enabled = true;
              };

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

        templates.cnpg-database-cluster.forgejo = {
          inherit namespace;
          overrideObjectStore = objectStoreName;

          cluster = {
            annotations = {
              "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
              "argocd.argoproj.io/sync-hook" = "PreSync";
            };

            spec = {
              imageName = "ghcr.io/cloudnative-pg/postgresql:18.1-minimal-trixie";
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
        secret.namespace = "forgejo";
      };

      garage.keys.forgejo = {
        cluster = "main";
        buckets = [
          "forgejo"
          "forgejo-lfs"
        ];
        secret.namespace = "forgejo";
      };
    };
}
