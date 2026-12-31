{ ... }:
{
  nixidy.envs.prod.apps.memos =
    { config, lib, ... }:
    let
      namespace = "memos";
      domain = config.noosphere.domain;
      host = "memos.${domain}";
      origin = "https://${host}";
      port = 5230;
      # The Cerberus database was restored on 2026-12-08; 0 fences the writer for a re-migration.
      replicas = 1;
      labels.app = "memos";
      healthCheck.httpGet = {
        path = "/healthz";
        port = "http";
      };

      # Legacy local attachments can store absolute paths under NixOS' dataDir.
      dataDir = "/var/lib/memos";
      dataClaim = "memos-data";
      storageFile = "memos-instance-setting-storage.json";
      # Both containers run as the image's non-root user, so the generated
      # settings can be owner-readable only and the PVC needs no root entrypoint.
      memosId = 10001;

      dbName = "pg-memos";
      objectStoreName = "memos-object-store";
      backupBucket = "memos-backup";
      backupSecret = "${backupBucket}-s3-secret-key";

      # The native GarageKey memos/memos writes this owner Secret (HOM-107).
      s3Credentials = [
        {
          name = "AWS_ACCESS_KEY_ID";
          valueFrom.secretKeyRef = {
            name = "memos-s3-secret-key";
            key = "MINIO_ACCESS_KEY_ID";
          };
        }
        {
          name = "AWS_SECRET_ACCESS_KEY";
          valueFrom.secretKeyRef = {
            name = "memos-s3-secret-key";
            key = "MINIO_SECRET_ACCESS_KEY";
          };
        }
      ];
      # AWS SDKs can send checksum trailers that Garage rejects.
      awsChecksumEnv = [
        {
          name = "AWS_REQUEST_CHECKSUM_CALCULATION";
          value = "when_required";
        }
        {
          name = "AWS_RESPONSE_CHECKSUM_VALIDATION";
          value = "when_required";
        }
      ];
      s3Config = {
        # Browser-facing endpoint: clients fetch presigned GET URLs directly.
        endpoint = "https://s3.main.garage.${domain}";
        region = "main";
        bucket = "memos";
        usePathStyle = true;
      };
      # 0.31 normalizes this 0.30 format into its storage registry.
      storageSettings = {
        key = "STORAGE";
        storageSetting = {
          storageType = "S3";
          filepathTemplate = "assets/{timestamp}_{uuid}_{filename}";
          uploadSizeLimitMb = 200;
          inherit s3Config;
        };
      };
      corsConfig.CORSRules = [
        {
          AllowedHeaders = [ "*" ];
          AllowedMethods = [
            "GET"
            "HEAD"
          ];
          AllowedOrigins = [ origin ];
          ExposeHeaders = [ "ETag" ];
          MaxAgeSeconds = 3000;
        }
      ];
    in
    {
      imports = [
        ../../../_modules/templates/database-template.nix
        ../../../_modules/templates/garage-object-store.nix
      ];

      garage.keys.${backupBucket} = {
        cluster = "backup";
        accessKeyId = "GKc10fa3e0ba218cda69dbf05c";
        secret.namespace = namespace;
      };

      applications.memos = {
        inherit namespace;
        createNamespace = true;
        syncPolicy.syncOptions.serverSideApply = true;
        # Server-side apply wants a server-side diff: the client-side one cannot predict the
        # fields the CNPG webhook defaults on the Cluster, so the app showed OutOfSync forever.
        compareOptions.serverSideDiff = true;

        resources.persistentVolumeClaims.${dataClaim} = {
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

        resources.deployments.memos = {
          metadata = { inherit namespace labels; };
          spec = {
            inherit replicas;
            strategy.type = "Recreate";
            selector.matchLabels = labels;
            template = {
              metadata.labels = labels;
              spec = {
                automountServiceAccountToken = false;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = memosId;
                  runAsGroup = memosId;
                  fsGroup = memosId;
                  fsGroupChangePolicy = "OnRootMismatch";
                  seccompProfile.type = "RuntimeDefault";
                };
                volumes = [
                  {
                    name = "data";
                    persistentVolumeClaim.claimName = dataClaim;
                  }
                  {
                    name = "storage-settings";
                    emptyDir.medium = "Memory";
                  }
                ];
                initContainers = [
                  {
                    name = "configure-storage";
                    image = "python:3.14-alpine@sha256:9585527f17c3a40b81ccc6ddaedf7c50752e761dab54968009f7a4b634d4cc67";
                    command = [ "python3" ];
                    args = [
                      "-c"
                      ''
                        import json
                        import os

                        settings = json.loads(os.environ["STORAGE_SETTINGS"])
                        settings["storageSetting"]["s3Config"].update(
                            accessKeyId=os.environ["AWS_ACCESS_KEY_ID"],
                            accessKeySecret=os.environ["AWS_SECRET_ACCESS_KEY"],
                        )
                        os.umask(0o077)
                        with open("/etc/secrets/${storageFile}", "w", encoding="utf-8") as file:
                            json.dump(settings, file)
                      ''
                    ];
                    env = s3Credentials ++ [
                      {
                        name = "STORAGE_SETTINGS";
                        value = builtins.toJSON storageSettings;
                      }
                    ];
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      capabilities.drop = [ "ALL" ];
                    };
                    resources = {
                      requests = {
                        cpu = "10m";
                        memory = "16Mi";
                      };
                      limits.memory = "64Mi";
                    };
                    volumeMounts = [
                      {
                        name = "storage-settings";
                        mountPath = "/etc/secrets";
                      }
                    ];
                  }
                ];
                containers = [
                  {
                    name = "memos";
                    # Match the Cerberus nixpkgs package; do not restore into an older schema.
                    image = "ghcr.io/usememos/memos:0.31.0@sha256:24c2707ddd8fbd2ceaa7a61ecab86a53cdcde640b24ce572b73da14b00b5785f";
                    workingDir = dataDir;
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      capabilities.drop = [ "ALL" ];
                    };
                    env = [
                      {
                        name = "MEMOS_ADDR";
                        value = "0.0.0.0";
                      }
                      {
                        name = "MEMOS_PORT";
                        value = toString port;
                      }
                      {
                        name = "MEMOS_DATA";
                        value = dataDir;
                      }
                      {
                        name = "MEMOS_INSTANCE_URL";
                        value = origin;
                      }
                      {
                        name = "MEMOS_DRIVER";
                        value = "postgres";
                      }
                      {
                        name = "MEMOS_DSN";
                        valueFrom.secretKeyRef = {
                          name = "${dbName}-app";
                          key = "uri";
                        };
                      }
                    ]
                    ++ awsChecksumEnv;
                    ports = [
                      {
                        name = "http";
                        containerPort = port;
                      }
                    ];
                    readinessProbe = healthCheck;
                    resources = {
                      requests = {
                        cpu = "20m";
                        memory = "80Mi";
                      };
                      limits.memory = "512Mi";
                    };
                    volumeMounts = [
                      {
                        name = "data";
                        mountPath = dataDir;
                      }
                      {
                        name = "storage-settings";
                        mountPath = "/etc/secrets";
                        readOnly = true;
                      }
                    ];
                  }
                ];
              };
            };
          };
        };
        resources.services.memos = {
          metadata = { inherit namespace labels; };
          spec = {
            type = "ClusterIP";
            selector = labels;
            ports = [
              {
                name = "http";
                inherit port;
                targetPort = "http";
              }
            ];
          };
        };
        ingresses.memos = {
          inherit namespace host port;
          service = "memos";
          tlsSecret = "memos-tls";
          auth.native = "Memos accounts";
          glance = {
            name = "Memos";
            # Dashboard Icons has only the black outline; glance-k8s
            # cannot auto-invert it. Use the filled upstream logo.
            icon = "https://cdn.jsdelivr.net/gh/usememos/memos@v0.31.0/web/public/logo.webp";
            description = "Notes";
            category = "productivity";
          };
        };

        # GarageBucket has no CORS field. The owner can replace the policy over
        # S3; only downloads are cross-origin, since uploads go through Memos.
        # While Cerberus still serves Memos, a full sync must leave its CORS alone.
        resources.jobs.memos-s3-cors = lib.mkIf (replicas > 0) {
          metadata = {
            inherit namespace;
            annotations = {
              "argocd.argoproj.io/hook" = "PostSync";
              "argocd.argoproj.io/hook-delete-policy" = "BeforeHookCreation";
            };
          };
          spec = {
            backoffLimit = 6;
            template.spec = {
              restartPolicy = "OnFailure";
              automountServiceAccountToken = false;
              containers = [
                {
                  name = "put-bucket-cors";
                  image = "amazon/aws-cli:2.42.7@sha256:ada60c30ec4b9883051944b5bdc75a4cf3f7efd848b5e106a70bb4bdef373aa0";
                  args = [
                    "--endpoint-url"
                    "http://garage-main.garage-operator.svc.cluster.local:3900"
                    "--region"
                    s3Config.region
                    "s3api"
                    "put-bucket-cors"
                    "--bucket"
                    s3Config.bucket
                    "--cors-configuration"
                    (builtins.toJSON corsConfig)
                  ];
                  env = s3Credentials ++ awsChecksumEnv;
                  resources = {
                    requests = {
                      cpu = "10m";
                      memory = "64Mi";
                    };
                    limits.memory = "256Mi";
                  };
                }
              ];
            };
          };
        };

        templates.garageObjectStore.${objectStoreName} = {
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

        # HOM-77: pinned to one node, so it must get its room back there.
        resources.clusters.pg-memos.spec.priorityClassName = "platform-critical";
        templates.cnpg-database-cluster.memos = {
          inherit namespace;
          overrideObjectStore = objectStoreName;
          # HOM-138: off Longhorn strict-local (2026-12-17). Moved without a restore: a second
          # instance on local-path, a switchover to it, then back to one instance; CNPG's
          # scale-down never removes the primary, so the Longhorn one went.
          storageClass = "local-path-cnpg";
          cluster.spec = {
            # HOM-225: 18.1 carried 18 Critical CVEs (Trivy), 18.7 none (scan 2026-12-17). A minor
            # update: same data directory, CNPG rolls it in place.
            imageName = "ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie@sha256:219bfbb7aba55a5bb19af7e4969aed6c8c88d1b6e86439a38df66ff3ce84fdcd";
            instances = 1;
            # Single-instance cluster cannot switch over; CNPG's default
            # primary PDB (minAvailable: 1) blocks draining luna forever (HOM-77).
            enablePDB = false;
            storage.size = "2Gi";
            walStorage.size = "2Gi";
            postgresql.parameters = {
              shared_buffers = "128MB";
              max_connections = "100";
              log_statement = "ddl";
            };
            resources = {
              requests = {
                cpu = "50m";
                memory = "256Mi";
              };
              limits.memory = "512Mi";
            };
            smartShutdownTimeout = 10;
            primaryUpdateMethod = "restart";
            plugins = [
              {
                isWALArchiver = true;
                parameters.barmanObjectName = objectStoreName;
              }
            ];
          };
          # Bootstrap CNPG's default app DB and owner for the owner-neutral restore.
          databases = [ ];
          backups = {
            scheduledBackups = [
              {
                metadata.namespace = namespace;
                spec = {
                  schedule = "0 30 2 * * *";
                  backupOwnerReference = "self";
                  immediate = true;
                };
              }
            ];
            onDemandBackups = [ ];
          };
        };
      };
    };
}
