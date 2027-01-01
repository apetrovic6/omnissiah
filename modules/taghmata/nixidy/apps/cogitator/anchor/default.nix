# Anchor: offline-first notes with phone apps, for the family.
# docs/manual.md "Anchor".
#
# Internal only, like KitchenOwl: the LAN's Traefik, and the Pangolin VPN away
# from home. Never add a public Pangolin resource for it.
#
# Pocket ID is the only login. The phone apps talk to the API with their own
# tokens, so no SSO middleware may sit in front of the host.
{ ... }: {
  nixidy.envs.prod.apps.anchor =
    { config, lib, ... }:
    let
      namespace = "anchor";
      domain = config.noosphere.domain;
      host = "anchor.${domain}";
      port = 3000;
      image = "ghcr.io/zhfahim/anchor:0.18.1@sha256:83121433fcbc60f1491f1d5c761d2bac59519884ad31d0c464b7fce931d75d8e";
      dbCluster = "pg-anchor";
      objectStore = "anchor-object-store";
      backupBucket = "anchor-backup";
      backupSecret = "${backupBucket}-s3-secret-key";
      reloaderHelpers = import ../../../_modules/reloader.nix { inherit lib; };
      labels = {
        app = "anchor";
      };
      # Answered by the API through the web server, so it covers both.
      health = {
        httpGet = {
          path = "/api/health";
          port = "http";
        };
        timeoutSeconds = 5;
      };
      fromSecret = name: secret: key: {
        inherit name;
        valueFrom.secretKeyRef = {
          name = secret;
          inherit key;
        };
      };
    in
    {
      imports = [
        ../../../_modules/templates/database-template.nix
        ../../../_modules/templates/garage-object-store.nix
      ];

      # Minted by the operator, so `importKey = false` stays
      # (_modules/garage-keys.nix).
      garage.keys.${backupBucket} = {
        cluster = "backup";
        importKey = false;
        # Recorded after the first apply: renders the permanent deletion fence.
        accessKeyId = "GKa4603ca0b4146d9c1cc11a5d";
        secret.namespace = namespace;
      };

      applications.anchor = {
        inherit namespace;
        createNamespace = true;
        inherit (reloaderHelpers) ignoreDifferences;
        syncPolicy.syncOptions.serverSideApply = true;
        # As in memos: a client-side diff can't predict the fields CNPG's webhook
        # sets on the Cluster, and the app would stay OutOfSync.
        compareOptions.serverSideDiff = true;

        # Attachments, profile pictures and the key that signs the login tokens
        # (`.jwt_secret`, made at the first start). The notes are in Postgres. A
        # ReadWriteOnce Longhorn volume with the default daily snapshot and NAS
        # backup.
        resources.persistentVolumeClaims.anchor-data = {
          metadata = {
            inherit namespace;
            annotations."argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
          };
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            storageClassName = "longhorn";
            resources.requests.storage = "5Gi";
          };
        };

        resources.configMaps.anchor-supervisord = {
          metadata = { inherit namespace; };
          data."supervisord.conf" = builtins.readFile ./supervisord.conf;
        };

        resources.deployments.anchor = {
          metadata = {
            inherit namespace labels;
            # Rolls the pod when the database password or the supervisord config
            # changes.
            annotations = reloaderHelpers.autoAnnotation;
          };
          spec = {
            replicas = 1;
            selector.matchLabels = labels;
            # The volume is ReadWriteOnce, and only one pod may run migrations.
            strategy.type = "Recreate";
            template = {
              metadata.labels = labels;
              spec = {
                automountServiceAccountToken = false;
                securityContext = {
                  runAsNonRoot = true;
                  # The image starts as root only for its embedded Postgres, which
                  # `PG_HOST` turns off.
                  runAsUser = 1000;
                  runAsGroup = 1000;
                  fsGroup = 1000;
                  fsGroupChangePolicy = "OnRootMismatch";
                  seccompProfile.type = "RuntimeDefault";
                };
                volumes = [
                  {
                    name = "data";
                    persistentVolumeClaim.claimName = "anchor-data";
                  }
                  {
                    name = "supervisord";
                    configMap.name = "anchor-supervisord";
                  }
                  {
                    name = "tmp";
                    emptyDir.sizeLimit = "256Mi";
                  }
                ];
                containers = [
                  {
                    name = "anchor";
                    inherit image;
                    env = [
                      {
                        # Also the Pocket ID callback's base.
                        name = "APP_URL";
                        value = "https://${host}";
                      }
                      # A public PKCE client (_tofunix/pharos/clients.nix): the
                      # phone apps log in with the same one, and can't keep a
                      # secret.
                      {
                        name = "OIDC_ENABLED";
                        value = "true";
                      }
                      {
                        name = "OIDC_PROVIDER_NAME";
                        value = "Pocket ID";
                      }
                      {
                        name = "OIDC_ISSUER_URL";
                        value = "https://id.${domain}";
                      }
                      {
                        name = "OIDC_CLIENT_ID";
                        value = "anchor";
                      }
                      {
                        name = "DISABLE_INTERNAL_AUTH";
                        value = "true";
                      }
                      {
                        name = "USER_SIGNUP";
                        value = "disabled";
                      }
                      {
                        # Access for AI apps.
                        name = "MCP_ENABLED";
                        value = "false";
                      }
                      # CNPG's Secret for the database `app` and its owner.
                      (fromSecret "PG_HOST" "${dbCluster}-app" "host")
                      (fromSecret "PG_PORT" "${dbCluster}-app" "port")
                      (fromSecret "PG_DATABASE" "${dbCluster}-app" "dbname")
                      (fromSecret "PG_USER" "${dbCluster}-app" "username")
                      (fromSecret "PG_PASSWORD" "${dbCluster}-app" "password")
                    ];
                    ports = [
                      {
                        name = "http";
                        containerPort = port;
                        protocol = "TCP";
                      }
                    ];
                    # It writes only to /data and /tmp.
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      capabilities.drop = [ "ALL" ];
                    };
                    volumeMounts = [
                      {
                        name = "data";
                        mountPath = "/data";
                      }
                      {
                        name = "supervisord";
                        mountPath = "/etc/supervisord.conf";
                        subPath = "supervisord.conf";
                        readOnly = true;
                      }
                      {
                        name = "tmp";
                        mountPath = "/tmp";
                      }
                    ];
                    # Migrations run before it listens: 3 s on a workstation. Up to 5
                    # minutes here.
                    startupProbe = health // {
                      periodSeconds = 5;
                      failureThreshold = 60;
                    };
                    readinessProbe = health // {
                      periodSeconds = 10;
                    };
                    livenessProbe = health // {
                      periodSeconds = 30;
                    };
                    # Under podman with an empty database: 168 MB just after the start.
                    resources = {
                      requests = {
                        cpu = "20m";
                        memory = "192Mi";
                      };
                      limits.memory = "768Mi";
                    };
                  }
                ];
              };
            };
          };
        };

        templates.garageObjectStore.${objectStore} = {
          inherit namespace;
          awsDefaultRegion = "backup";
          destinationPath = "s3://${backupBucket}/backups";
          endpointUrl = "http://garage-backup.garage-operator.svc.cluster.local:3900";
          S3Credentials = {
            accessKeyId = {
              name = backupSecret;
              key = "MINIO_ACCESS_KEY_ID";
            };
            secretAccessKey = {
              name = backupSecret;
              key = "MINIO_SECRET_ACCESS_KEY";
            };
          };
        };

        # CNPG bootstraps the database `app`, owned by `app`. The migrations need no
        # extensions.
        # HOM-77: pinned to one node, so it must get its room back there.
        resources.clusters.pg-anchor.spec.priorityClassName = "platform-critical";
        templates.cnpg-database-cluster.anchor = {
          inherit namespace;
          overrideObjectStore = objectStore;
          storageClass = "local-path-cnpg";
          cluster.spec = {
            imageName = "ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie@sha256:219bfbb7aba55a5bb19af7e4969aed6c8c88d1b6e86439a38df66ff3ce84fdcd";
            # One instance, like memos: the cluster is short of memory. Its volume
            # is on one node, so if that node is lost the database comes back from
            # the backup.
            instances = 1;
            # The default primary PDB of a single instance blocks node drains.
            enablePDB = false;
            storage.size = "2Gi";
            walStorage.size = "2Gi";
            postgresql.parameters = {
              shared_buffers = "128MB";
              max_connections = "50";
              log_statement = "ddl";
            };
            resources = {
              requests = {
                cpu = "20m";
                memory = "192Mi";
              };
              limits.memory = "512Mi";
            };
            smartShutdownTimeout = 10;
            primaryUpdateMethod = "restart";
            plugins = [
              {
                isWALArchiver = true;
                parameters.barmanObjectName = objectStore;
              }
            ];
          };
          databases = [ ];
          backups = {
            scheduledBackups = [
              {
                metadata.namespace = namespace;
                spec = {
                  schedule = "0 15 3 * * *";
                  backupOwnerReference = "self";
                  immediate = true;
                };
              }
            ];
            onDemandBackups = [ ];
          };
        };

        resources.services.anchor = {
          metadata = { inherit namespace labels; };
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

        ingresses.anchor-ip-root = {
          inherit namespace host;
          service = "anchor";
          port = 80;
          tlsSecret = "anchor-tls";
          auth.native = "Pocket ID only; the phone apps use the API with their own tokens";
          glance = {
            name = "Anchor";
            icon = "https://cdn.jsdelivr.net/gh/selfhst/icons@main/png/anchor-notes.png";
            description = "Offline notes with phone apps";
            family = "Notes and lists to share";
            id = "anchor";
            parent = "anchor";
            category = "productivity";
          };
        };
      };
    };
}
