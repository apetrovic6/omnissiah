{ ... }: {
  nixidy.envs.prod.apps.pocket-id =
    {
      charts,
      config,
      vars,
      ingressAnnotations,
      ...
    }:
    let
      namespace = "pocket-id";
      domain = config.noosphere.domain;
      db-cluster-name = "pg-pocket-id";
      objectStoreName = "pocket-id-object-store";
    in
    {
      imports = [
        ../../../_modules/templates/garage-object-store.nix
        ../../../_modules/templates/database-template.nix
      ];

      applications.pocket-id = {
        inherit namespace;
        createNamespace = true;

        sopsSecrets = [ "pocket-id-encryption-key" ];

        templates.garageObjectStore."${objectStoreName}" = {
          inherit namespace;
          # Migrated off the failing NFS-backed `garage` cluster onto the
          # operator-managed `garage-backup` cluster (its pocket-id bucket/key
          # are provisioned and the creds are reflected as pocket-id-s3-secret-key).
          awsDefaultRegion = "backup";
          destinationPath = "s3://pocket-id/backups";
          endpointUrl = "http://garage-backup.garage-operator.svc.cluster.local:3900";
          S3Credentials = {
            accessKeyId = {
              name = "pocket-id-s3-secret-key";
              key = "MINIO_ACCESS_KEY_ID";
            };
            secretAccessKey = {
              name = "pocket-id-s3-secret-key";
              key = "MINIO_SECRET_ACCESS_KEY";
            };
          };
        };

        helm.releases.pocket-id = {
          chart = charts.anza-labs.pocket-id;
          values = {
            replicaCount = 1;
            host = "id.${domain}";

            pocketID.image = {
              tag = "v2.19.3";
            };

            # 7-day usage: memory p95 34.4 Mi / max 46.9 Mi, CPU p90 0.0011
            # cores. Request keeps it out of BestEffort; no CPU limit.
            pocketID.resources.requests = {
              cpu = "5m";
              memory = "48Mi";
            };

            config = {
              create = true;
              ui = {
                settings = {
                  app = {
                    emailsVerified = true;
                  };
                };
              };
            };

            secret = {
              create = false;
              name = "${db-cluster-name}-app";
            };

            ingress = {
              enabled = true;
              annotations = ingressAnnotations {
                entrypoints = "web,websecure";
                protect = true;
                glance = {
                  name = "Pocket ID";
                  icon = "https://cdn.jsdelivr.net/gh/selfhst/icons@main/svg/pocket-id.svg";
                  url = "https://id.${domain}";
                  description = "Identity Provider";
                  id = "pocket-id";
                  parent = "pocket-id";
                  category = "platform";
                };
              };

              className = "traefik";
              host = "id.${domain}";
              paths = [
                {
                  path = "/";
                  pathType = "Prefix";
                }
              ];
              tls = [
                {
                  secretName = "pocket-id-tls";
                  hosts = [ "id.${domain}" ];
                }
              ];
            };

            timeZone = "Europe/Zagreb";
          };
        };

        resources.statefulSets.pocket-id.spec.template.spec.containers.pocket-id.env = {
          DB_CONNECTION_STRING.valueFrom.secretKeyRef = {
            name = "${db-cluster-name}-app";
            key = "uri";
          };
          ENCRYPTION_KEY.valueFrom.secretKeyRef = {
            name = "pocket-id-encryption-key";
            key = "encryption-key";
          };
          AUDIT_LOG_RETENTION_DAYS.value = "7";
        };

        templates.cnpg-database-cluster.pocket-id = {
          inherit namespace;
          overrideObjectStore = objectStoreName;

          cluster = {
            annotations = {
              "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
              "argocd.argoproj.io/sync-hook" = "PreSync";
            };

            spec = {
              # Two instances (was 3; user decision 2026-12-01): every app's
              # login goes through Pocket ID, so it keeps a standby, but the
              # DB is 12 MB and one standby is enough. primaryUpdateMethod
              # stays at CNPG's default (restart): a rolling update restarts the
              # primary in place, a few seconds for 12 MB, and it stays on its
              # node instead of moving to the one standby.
              instances = 2;

              # HOM-52: 7-day usage per instance (VictoriaMetrics): memory p95
              # 130 Mi / max 146 Mi, CPU p90 0.043 cores. Request keeps the
              # instances out of BestEffort and is >= shared_buffers (128 MB,
              # the template default); the 1Gi limit bounds a runaway query.
              # No CPU limit.
              resources = {
                requests = {
                  cpu = "50m";
                  memory = "160Mi";
                };
                limits.memory = "1Gi";
              };

              storage.size = "50Gi";
              walStorage.size = "50Gi";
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

      garage.keys.pocket-id = {
        cluster = "backup";
        stage = "fenced";
        accessKeyId = "GK19ff07aa5a331260156e67d7";
        secret.namespace = "pocket-id";
      };
    };
}
