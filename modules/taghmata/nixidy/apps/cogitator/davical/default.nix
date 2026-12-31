{ ... }:
{
  nixidy.envs.prod.apps.davical =
    { config, lib, ... }:
    let
      namespace = "davical";
      host = "dav.${config.noosphere.domain}";
      port = 8080;
      # 0 fences the HTTP writer and both maintenance writers (docs/manual.md "DAViCal cutover from Cerberus").
      replicas = 1; # live since 2026-12-08: restored from cerberus, parity identical (348 rows, fingerprint 0a158b6c)
      labels.app = "davical";
      # Replace only after pushing the Nix image to Zot (docs/manual.md
      # "Upgrading davical-go"). Use the registry manifest digest. The repository
      # is anonymous-read like homelab/figcraft-server: public upstream binaries
      # and a CA bundle only, so no imagePullSecret.
      digest = "sha256:4ff0073a7b45ead4d612e48543cbc1b6564fc3aa597e7f55ddd4e288beceec76"; # pushed 2026-12-15 from .#davical-go-image (davical-go 1.0.6)
      image = "zot.${config.noosphere.domain}/homelab/davical-go@${digest}";
      dbCluster = "pg-davical";
      objectStore = "davical-object-store";
      backupBucket = "davical-backup";
      backupSecret = "${backupBucket}-s3-secret-key";
      timeZone = "Europe/Zagreb";

      podSecurity = {
        runAsNonRoot = true;
        runAsUser = 65532;
        runAsGroup = 65532;
        seccompProfile.type = "RuntimeDefault";
      };
      container = {
        inherit image;
        name = "davical";
        securityContext = {
          allowPrivilegeEscalation = false;
          readOnlyRootFilesystem = true;
          capabilities.drop = [ "ALL" ];
        };
        # davical-go builds a whole REPORT/GET response in memory: 128Mi was OOMKilled on the first
        # full address-book REPORT (319 vCards) at go-live. Cerberus's podman ran it unlimited.
        # GOMEMLIMIT keeps the Go GC working below the cgroup limit.
        resources = {
          requests = {
            cpu = "25m";
            memory = "64Mi";
          };
          limits.memory = "512Mi";
        };
        env = [
          {
            name = "DATABASE";
            valueFrom.secretKeyRef = {
              name = "${dbCluster}-app";
              key = "uri";
            };
          }
          {
            name = "TZ";
            value = timeZone;
          }
          {
            name = "GOMEMLIMIT";
            value = "400MiB";
          }
        ];
      };
    in
    assert lib.assertMsg (builtins.match "sha256:[0-9a-f]{64}" digest != null)
      "DAViCal: push .#davical-go-image to zot.noosphere.uk/homelab/davical-go:<version> and pin its manifest digest in modules/taghmata/nixidy/apps/cogitator/davical/default.nix.";
    {
      imports = [
        ../../../_modules/templates/database-template.nix
        ../../../_modules/templates/garage-object-store.nix
      ];

      garage.keys.${backupBucket} = {
        cluster = "backup";
        accessKeyId = "GKd5002654385e0ede6f9bc489";
        secret.namespace = namespace;
      };

      applications.davical = {
        inherit namespace;
        createNamespace = true;
        syncPolicy = {
          autoSync.enable = false;
          syncOptions.serverSideApply = true;
        };
        # Server-side apply wants a server-side diff: the client-side one cannot predict the
        # fields the CNPG webhook defaults on the Cluster, so the app showed OutOfSync forever.
        compareOptions.serverSideDiff = true;
        sopsSecrets = [ "davical-k8s-secret-key" ];

        resources.deployments.davical = {
          metadata = { inherit namespace labels; };
          spec = {
            inherit replicas;
            strategy.type = "Recreate";
            selector.matchLabels = labels;
            template = {
              metadata.labels = labels;
              spec = {
                automountServiceAccountToken = false;
                securityContext = podSecurity;
                containers = [
                  (
                    container
                    // {
                      ports = [
                        {
                          name = "http";
                          containerPort = port;
                        }
                      ];
                      # TZDist lists zones without auth and returns 500 on a DB
                      # error. Filter to a far-future cutoff to avoid listing data.
                      readinessProbe.httpGet = {
                        path = "/timezones/zones?changedsince=9999-12-31T23:59:59Z";
                        port = "http";
                      };
                      # The landing page needs no DB call. A DB outage should
                      # remove the pod from service, not make kubelet restart it.
                      livenessProbe.httpGet = {
                        path = "/";
                        port = "http";
                      };
                      env = container.env ++ [
                        {
                          name = "LISTEN";
                          value = ":${toString port}";
                        }
                        {
                          name = "BASE_URL";
                          value = "https://${host}";
                        }
                        {
                          name = "SERVER_DISPLAYNAME";
                          value = "UGALA CalDAV";
                        }
                        {
                          name = "ENABLE_SCHEDULING";
                          value = "true";
                        }
                        {
                          name = "ENABLE_AUTO_SCHEDULE";
                          value = "true";
                        }
                        {
                          name = "SECRET_KEY";
                          valueFrom.secretKeyRef = {
                            name = "davical-secret-key";
                            key = "secret-key";
                          };
                        }
                      ];
                    }
                  )
                ];
              };
            };
          };
        };
        resources.services.davical = {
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
        ingresses.davical = {
          inherit namespace host port;
          service = "davical";
          tlsSecret = "davical-tls";
          auth.native = "DAViCal's own CalDAV/CardDAV login";
          glance = {
            name = "DAViCal";
            # glance-k8s does not resolve mdi: shorthands.
            icon = "https://api.iconify.design/mdi/calendar.svg?color=%238ac7ff";
            description = "Calendars and contacts";
            category = "productivity";
          };
        };

        resources.cronJobs =
          lib.mapAttrs
            (name: schedule: {
              metadata = { inherit namespace; };
              spec = {
                inherit schedule timeZone;
                suspend = replicas == 0;
                concurrencyPolicy = "Forbid";
                # Do not replay old ticks when the cutover fence is lifted.
                startingDeadlineSeconds = 600;
                jobTemplate = {
                  metadata.labels.app = "davical-cron";
                  spec = {
                    backoffLimit = 1;
                    template = {
                      metadata.labels.app = "davical-cron";
                      spec = {
                        automountServiceAccountToken = false;
                        restartPolicy = "Never";
                        securityContext = podSecurity;
                        containers = [
                          (
                            container
                            // {
                              command = [ "/davical-cron" ];
                              args = [ name ];
                            }
                          )
                        ];
                      };
                    };
                  };
                };
              };
            })
            {
              refresh-alarms = "*/5 * * * *";
              tz-update = "17 3 * * *";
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

        resources.clusters.${dbCluster}.spec = {
          affinity.podAntiAffinityType = "required";
          priorityClassName = "platform-critical"; # HOM-77: pinned to its nodes, so it must get its room back there
        };
        templates.cnpg-database-cluster.davical = {
          inherit namespace;
          overrideObjectStore = objectStore;
          # HOM-138: off Longhorn strict-local.
          storageClass = "local-path-cnpg";
          cluster.spec = {
            # HOM-225: 18.1 carried 18 Critical CVEs (Trivy), 18.7 one. A minor
            # update: same data directory, CNPG rolls it in place.
            imageName = "ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie@sha256:219bfbb7aba55a5bb19af7e4969aed6c8c88d1b6e86439a38df66ff3ce84fdcd";
            instances = 2;
            postgresql.parameters = {
              shared_buffers = "64MB";
              max_connections = "50";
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
                parameters.barmanObjectName = objectStore;
              }
            ];
          };
          # CNPG creates app and its owner; the runbook populates the empty DB.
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
      };
    };
}
