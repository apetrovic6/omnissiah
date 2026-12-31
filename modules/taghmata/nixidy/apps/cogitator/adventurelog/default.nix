# AdventureLog (HOM-276): a travel log and trip planner.
# docs/manual.md "AdventureLog (HOM-276)".
#
# Internal only, like adventurelog: the LAN's Traefik, and the Pangolin VPN away
# from home. Never add a public Pangolin resource for it.
#
# Logins are Pocket ID and AdventureLog's own accounts side by side, and guest
# links need no login at all, so no SSO middleware may sit in front of the host.
{ ... }: {
  nixidy.envs.prod.apps.adventurelog =
    { config, lib, ... }:
    let
      namespace = "adventurelog";
      domain = config.noosphere.domain;
      host = "adventurelog.${domain}";
      image = "ghcr.io/seanmorley15/adventurelog:v0.14.0@sha256:9b375cba3ba49cca2d020c0b0b6932a3153d8e3dbc08075c1c9384bfd4797807";
      # Also the provider ID, which is part of the login callback's path.
      # The same ID is in _tofunix/pharos/clients.nix.
      oidcClientId = "adventurelog";
      dbCluster = "pg-adventurelog";
      objectStore = "adventurelog-object-store";
      backupBucket = "adventurelog-backup";
      backupSecret = "${backupBucket}-s3-secret-key";
      reloaderHelpers = import ../../../_modules/reloader.nix { inherit lib; };
      labels = {
        app = "adventurelog";
      };
      health = {
        httpGet = {
          path = "/health";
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
        # Recorded after the first sync: renders the permanent deletion fence.
        accessKeyId = "GK4f3bb501f02f0c2e0cfcd3db";
        secret.namespace = namespace;
      };

      applications.adventurelog = {
        inherit namespace;
        createNamespace = true;
        inherit (reloaderHelpers) ignoreDifferences;
        syncPolicy.syncOptions.serverSideApply = true;
        # As in memos: a client-side diff can't predict the fields CNPG's webhook
        # sets on the Cluster, and the app would stay OutOfSync.
        compareOptions.serverSideDiff = true;

        sopsSecrets = [ "adventurelog-secret" ];

        resources.configMaps.adventurelog-config = {
          metadata = { inherit namespace labels; };
          data."pocket-id.py" = builtins.readFile ./pocket-id.py;
        };

        # Uploaded photos and files, and the world data the app downloads once
        # (without it every start imports 150,000 cities again). The rest is in
        # Postgres. A
        # ReadWriteOnce Longhorn volume with the default daily snapshot and NAS
        # backup.
        resources.persistentVolumeClaims.adventurelog-data = {
          metadata = {
            inherit namespace;
            annotations."argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
          };
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            storageClassName = "longhorn";
            resources.requests.storage = "10Gi";
          };
        };

        resources.deployments.adventurelog = {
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
                # One container runs nginx, Django, the web frontend, memcached
                # and the job worker under supervisord. It is built to start as
                # root and writes to its own nginx.conf.
                securityContext.seccompProfile.type = "RuntimeDefault";
                volumes = [
                  {
                    name = "data";
                    persistentVolumeClaim.claimName = "adventurelog-data";
                  }
                  {
                    name = "config";
                    configMap.name = "adventurelog-config";
                  }
                ];
                containers = [
                  {
                    name = "adventurelog";
                    inherit image;
                    # The image's own entrypoint prepares the database, then runs
                    # this instead of its default command.
                    args = [
                      "bash"
                      "-c"
                      "python manage.py shell < /config/pocket-id.py && exec supervisord -c /aio/supervisord.conf"
                    ];
                    env = [
                      {
                        # Also the login callback's base.
                        name = "SITE_URL";
                        value = "https://${host}";
                      }
                      {
                        # Nobody signs up alone with a password...
                        name = "DISABLE_REGISTRATION";
                        value = "true";
                      }
                      {
                        # ...but a first Pocket ID login makes an account. Pocket
                        # ID lets in the group `users` only.
                        name = "SOCIALACCOUNT_ALLOW_SIGNUP";
                        value = "true";
                      }
                      {
                        # For two people: one web worker and one job at a time.
                        name = "GUNICORN_WORKERS";
                        value = "1";
                      }
                      {
                        name = "WORKER_CONCURRENCY";
                        value = "1";
                      }
                      {
                        # The first start makes this admin account.
                        name = "DJANGO_ADMIN_USERNAME";
                        value = "admin";
                      }
                      {
                        name = "DJANGO_ADMIN_EMAIL";
                        value = "admin@${host}";
                      }
                      (fromSecret "DJANGO_ADMIN_PASSWORD" "adventurelog-secret" "admin-password")
                      # Kept out of the media volume, where the app would put it.
                      (fromSecret "SECRET_KEY" "adventurelog-secret" "secret-key")
                      # CNPG's Secret for the database `app` and its owner.
                      (fromSecret "PGHOST" "${dbCluster}-app" "host")
                      (fromSecret "POSTGRES_DB" "${dbCluster}-app" "dbname")
                      (fromSecret "POSTGRES_USER" "${dbCluster}-app" "username")
                      (fromSecret "POSTGRES_PASSWORD" "${dbCluster}-app" "password")
                      # Read by pocket-id.py. OpenTofu writes the Secret
                      # (_tofunix/pharos/clients.nix); until its first apply the
                      # pod waits in CreateContainerConfigError.
                      {
                        name = "OIDC_CLIENT_ID";
                        value = oidcClientId;
                      }
                      (fromSecret "OIDC_CLIENT_SECRET" "adventurelog-oidc" "client-secret")
                      {
                        name = "OIDC_SERVER_URL";
                        value = "https://id.${domain}";
                      }
                    ];
                    ports = [
                      {
                        name = "http";
                        containerPort = 80;
                        protocol = "TCP";
                      }
                    ];
                    # Root, but only what memcached's switch to `nobody`, nginx's
                    # workers and the media files need.
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      capabilities = {
                        drop = [ "ALL" ];
                        add = [
                          "CHOWN"
                          "DAC_OVERRIDE"
                          "FOWNER"
                          "KILL"
                          "NET_BIND_SERVICE"
                          "SETGID"
                          "SETUID"
                        ];
                      };
                    };
                    volumeMounts = [
                      {
                        name = "data";
                        mountPath = "/code/media";
                      }
                      {
                        name = "config";
                        mountPath = "/config";
                        readOnly = true;
                      }
                    ];
                    # The first start downloads and imports the world's cities before
                    # it listens: minutes. Later starts skip that. Up to 20 minutes.
                    startupProbe = health // {
                      periodSeconds = 10;
                      failureThreshold = 120;
                    };
                    readinessProbe = health // {
                      periodSeconds = 10;
                    };
                    livenessProbe = health // {
                      periodSeconds = 30;
                    };
                    # Upstream asks for 2 GB at the first start. Measured under
                    # podman with one worker: 210 MiB at most during the import,
                    # 270 MiB of its own memory once running (HOM-276).
                    resources = {
                      requests = {
                        cpu = "20m";
                        memory = "320Mi";
                      };
                      limits.memory = "1Gi";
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

        # CNPG bootstraps the database `app`, owned by `app`. Only a superuser may
        # add PostGIS, so CNPG does it, before the app's migrations.
        resources.clusters.${dbCluster}.spec = {
          bootstrap.initdb.postInitApplicationSQL = [
            "CREATE EXTENSION postgis;"
          ];
          # HOM-77: pinned to one node, so it must get its room back there.
          priorityClassName = "platform-critical";
        };

        templates.cnpg-database-cluster.adventurelog = {
          inherit namespace;
          overrideObjectStore = objectStore;
          storageClass = "local-path-cnpg";
          cluster.spec = {
            # The only PostGIS image CNPG builds for Debian trixie is "standard"
            # (900 MB with locales and other extensions).
            imageName = "ghcr.io/cloudnative-pg/postgis:18-3-standard-trixie@sha256:2c8bf3a66823cc7552897fec8d54a2c8015c4ef91455eabac51920fba685758f";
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

        resources.services.adventurelog = {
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

        ingresses.adventurelog-ip-root = {
          inherit namespace host;
          service = "adventurelog";
          port = 80;
          tlsSecret = "adventurelog-tls";
          auth.native = "own accounts and Pocket ID; guest links need no login";
          glance = {
            name = "AdventureLog";
            icon = "di:adventure-log";
            description = "Travel log and trip planner";
            family = "Plan trips and keep a travel diary";
            id = "adventurelog";
            parent = "adventurelog";
            category = "productivity";
          };
        };
      };
    };
}
