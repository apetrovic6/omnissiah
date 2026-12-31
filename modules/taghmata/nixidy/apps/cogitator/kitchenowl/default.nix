# KitchenOwl (HOM-317): a shared shopping list with phone apps.
# docs/manual.md "KitchenOwl (HOM-317)".
#
# Internal only, like excalidraw and obsidian: the LAN's Traefik, and the
# Pangolin VPN away from home. Never add a public Pangolin resource for it.
#
# Logins are KitchenOwl's own accounts and Pocket ID side by side. The phone
# apps talk to the API with their own tokens, so no SSO middleware may sit in
# front of the host.
{ ... }: {
  nixidy.envs.prod.apps.kitchenowl =
    { config, lib, ... }:
    let
      namespace = "kitchenowl";
      domain = config.noosphere.domain;
      host = "kitchenowl.${domain}";
      port = 8080;
      image = "tombursch/kitchenowl:v0.9.1@sha256:e7526a4df44c779dfd70da6e46d9ec77b2d934fbafd1e7ebbcab75e4d49d8ac1";
      dbCluster = "pg-kitchenowl";
      objectStore = "kitchenowl-object-store";
      backupBucket = "kitchenowl-backup";
      backupSecret = "${backupBucket}-s3-secret-key";
      reloaderHelpers = import ../../../_modules/reloader.nix { inherit lib; };
      labels = {
        app = "kitchenowl";
      };
      # Upstream's fixed health path (backend/app/api/register_controller.py),
      # not a secret: the image's own HEALTHCHECK uses it.
      health = {
        httpGet = {
          path = "/api/health/8M4F88S8ooi4sMbLBfkkV7ctWwgibW6V";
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
        accessKeyId = "GK1463938a760567809c0926a9";
        secret.namespace = namespace;
      };

      applications.kitchenowl = {
        inherit namespace;
        createNamespace = true;
        inherit (reloaderHelpers) ignoreDifferences;
        syncPolicy.syncOptions.serverSideApply = true;
        # As in memos: a client-side diff can't predict the fields CNPG's webhook
        # sets on the Cluster, and the app would stay OutOfSync.
        compareOptions.serverSideDiff = true;

        sopsSecrets = [ "kitchenowl-secret" ];

        # Only the uploaded pictures; everything else is in Postgres. A
        # ReadWriteOnce Longhorn volume with the default daily snapshot and NAS
        # backup.
        resources.persistentVolumeClaims.kitchenowl-data = {
          metadata = {
            inherit namespace;
            annotations."argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
          };
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            storageClassName = "longhorn";
            resources.requests.storage = "2Gi";
          };
        };

        resources.deployments.kitchenowl = {
          metadata = {
            inherit namespace labels;
            # Rolls the pod when the Pocket ID client secret or the database
            # password changes.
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
                  # The image starts as root and drops to this user itself;
                  # started as it, the entrypoint skips that step.
                  runAsUser = 1000;
                  runAsGroup = 1000;
                  fsGroup = 1000;
                  fsGroupChangePolicy = "OnRootMismatch";
                  seccompProfile.type = "RuntimeDefault";
                };
                volumes = [
                  {
                    name = "data";
                    persistentVolumeClaim.claimName = "kitchenowl-data";
                  }
                  {
                    name = "tmp";
                    emptyDir.sizeLimit = "256Mi";
                  }
                ];
                containers = [
                  {
                    name = "kitchenowl";
                    inherit image;
                    env = [
                      {
                        # Also the Pocket ID callback's base.
                        name = "FRONT_URL";
                        value = "https://${host}";
                      }
                      {
                        # Read once at start, over the network: while Pocket ID
                        # is down the app can't start, but a running one goes on.
                        name = "OIDC_ISSUER";
                        value = "https://id.${domain}";
                      }
                      {
                        # The default, spelled out: an admin or Pocket ID makes
                        # the accounts, nobody signs up alone.
                        name = "OPEN_REGISTRATION";
                        value = "false";
                      }
                      {
                        name = "DB_DRIVER";
                        value = "postgresql";
                      }
                      # uWSGI drops requests whose headers pass 4 KiB, and Traefik
                      # answers 502. The browser also sends every cookie set for
                      # ${domain}, which can be more than that.
                      {
                        name = "UWSGI_BUFFER_SIZE";
                        value = "32768";
                      }
                      {
                        name = "UWSGI_HTTP_BUFFER_SIZE";
                        value = "32768";
                      }
                      # CNPG's Secret for the database `app` and its owner.
                      (fromSecret "DB_HOST" "${dbCluster}-app" "host")
                      (fromSecret "DB_PORT" "${dbCluster}-app" "port")
                      (fromSecret "DB_NAME" "${dbCluster}-app" "dbname")
                      (fromSecret "DB_USER" "${dbCluster}-app" "username")
                      (fromSecret "DB_PASSWORD" "${dbCluster}-app" "password")
                      # Written by OpenTofu (_tofunix/pharos/clients.nix). Until
                      # its first apply the pod waits in
                      # CreateContainerConfigError.
                      (fromSecret "OIDC_CLIENT_ID" "kitchenowl-oidc" "client-id")
                      (fromSecret "OIDC_CLIENT_SECRET" "kitchenowl-oidc" "client-secret")
                      (fromSecret "JWT_SECRET_KEY" "kitchenowl-secret" "jwt-secret-key")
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
                        name = "tmp";
                        mountPath = "/tmp";
                      }
                    ];
                    # Migrations and the default items run before it listens:
                    # 15 s on a workstation. Up to 5 minutes here.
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
                    # Upstream gives no numbers. Under podman with an empty
                    # database: 157-171 MB just after the start.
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

        # CNPG bootstraps the database `app`, owned by `app`. KitchenOwl's
        # migrations add fuzzystrmatch and unaccent themselves: both are trusted
        # extensions, and in the minimal image.
        # HOM-77: pinned to one node, so it must get its room back there.
        resources.clusters.pg-kitchenowl.spec.priorityClassName = "platform-critical";
        templates.cnpg-database-cluster.kitchenowl = {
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
                  schedule = "0 45 2 * * *";
                  backupOwnerReference = "self";
                  immediate = true;
                };
              }
            ];
            onDemandBackups = [ ];
          };
        };

        resources.services.kitchenowl = {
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

        ingresses.kitchenowl-ip-root = {
          inherit namespace host;
          service = "kitchenowl";
          port = 80;
          tlsSecret = "kitchenowl-tls";
          auth.native = "own accounts and Pocket ID; the phone apps use the API with their own tokens";
          glance = {
            name = "KitchenOwl";
            icon = "di:kitchenowl";
            description = "Shared shopping list";
            family = "Shopping list and recipes";
            id = "kitchenowl";
            parent = "kitchenowl";
            category = "productivity";
          };
        };
      };
    };
}
