# The yarr media stack: Seerr, the *arr applications, SABnzbd and Aurral, in one
# namespace and on one PostgreSQL cluster.
#
# What they share is declared here: the namespace, the pg-yarr cluster with a
# database and role per application, and the object store its backups go to.
# Those resources are defined on the `seerr` application, not on one of their
# own, because that is where they have always been rendered
# (manifests/prod/seerr). Moving them to another application would make
# ArgoCD prune them from one and create them in the other, and that includes
# the database cluster.
{ self, ... }: {

  nixidy.envs.prod.apps.yarr =
    { lib, vars, ... }:
    let
      namespace = "yarr";
      db-cluster-name = "pg-yarr-2";
      objectStoreName = "yarr-object-store";

      arr = args: import ./_arr.nix (args // { inherit lib; });
      # The Servarr apps' Ingress auth mode (_modules/ingress.nix).
      servarrLogin = "Servarr forms login, set in config.xml on its config volume (not in this repo)";
    in
    {
      imports = [
        ../../../_modules/templates/garage-object-store.nix
        ../../../_modules/templates/database-template.nix
        ./_seerr
        ./_sabnzbd
        ./_aurral
        ./_maintainerr
        ./_recyclarr
        ./_exportarr
        ./_decluttarr
        ./_chaptarr
        (arr {
          name = "radarr";
          image = "lscr.io/linuxserver/radarr:7.1.2@sha256:19c62708aa10459ab1a71261e0b3d4827f619a08a6b0d9b10deea854b587f25a";
          reloader = true;
          port = 7878;
          description = "Pvr";
          auth.native = servarrLogin;
          # Lower case here and upper case on the others. Kept as deployed: the
          # variable names are part of the rendered Deployment.
          envPrefix = "radarr";
          # 2026-12-10..28 (HOM-141): memory p99 338 Mi / max 472 Mi, CPU p90 0.114 cores.
          resources = {
            requests.cpu = "120m";
            requests.memory = "352Mi";
          };
        })
        (arr {
          name = "sonarr";
          image = "lscr.io/linuxserver/sonarr:4.0.20@sha256:d6bac2bcea29983e4588289bfcea8264639a7f2fce5d2a71af2c4283c15e9293";
          reloader = true;
          port = 8989;
          description = "Pvr";
          auth.native = servarrLogin;
          # 7-day usage: memory p95 246 Mi / max 273 Mi, CPU p90 0.059 cores.
          resources = {
            requests.cpu = "60m";
            requests.memory = "288Mi";
          };
        })
        (arr {
          name = "lidarr";
          image = "lscr.io/linuxserver/lidarr:3.1.6@sha256:a41dc107e2ef71a8f6dd4dffb0e3d996dbdf1861203198f59b8a522953d1e77d";
          reloader = true;
          port = 8686;
          description = "Music collection manager";
          auth.native = servarrLogin;
          # 7-day usage: memory p95 254 Mi / max 278 Mi, CPU p90 0.075 cores.
          resources = {
            requests.cpu = "80m";
            requests.memory = "304Mi";
          };
        })
        (arr {
          name = "prowlarr";
          image = "lscr.io/linuxserver/prowlarr:3.2.1@sha256:e89b1e7cabe90c1764742170febaaf01bb8feb2e59c1bbcdb76a3db20fd33c3f";
          reloader = true;
          port = 9696;
          description = "Indexer Management";
          auth.native = servarrLogin;
          mediaLibrary = false;
          # 7-day usage: memory p95 156 Mi / max 188 Mi, CPU p90 0.051 cores.
          resources = {
            requests.cpu = "60m";
            requests.memory = "192Mi";
          };
        })
        (arr {
          name = "bazarr";
          image = "lscr.io/linuxserver/bazarr:1.6.3@sha256:80949d78aac6b9b1fb7a242b480e74b0370a80be966fc14bdd2133ecd93098fa";
          port = 6767;
          description = "Subtitle manager";
          # Bazarr runs without a login of its own and its page embeds its API
          # key (full API access, the Sonarr/Radarr keys it stores included),
          # so Pocket ID is in front (HOM-262, docs/manual.md "Bazarr behind
          # Pocket ID (HOM-262)").
          sso.groups = [ "admin" ];
          dbEnv = "bazarr";
          # Python, not .NET: no GC tuning (HOM-139).
          dotnetGcTuning = false;
          # Audio-based subtitle sync (ffsubsync) decodes whole audio tracks;
          # keep it from taking over a 4-core node (the CPU limit predates
          # HOM-141 and stays).
          #
          # No memory request before HOM-141: scoring counted bazarr as
          # 100m/200Mi. KRR 2026-12-13 (78 h of VictoriaMetrics, memory =
          # max + 15 %, CPU = p95): 326Mi / 211m -> 384Mi / 225m; memory now
          # 288Mi (p99 260Mi, max 388Mi, 2026-12-10..28). The CPU
          # request rises from 100m to its p95 (ffsubsync bursts); no memory
          # limit, the pattern here never set one.
          resources = {
            requests.cpu = "225m";
            requests.memory = "288Mi";
            limits.cpu = "1";
          };
        })
      ];

      # Passed to the applications above as the `yarr` module argument.
      _module.args.yarr = {
        inherit namespace;
        dbClusterName = db-cluster-name;
        apiKeysChecksum = builtins.hashFile "sha256" (vars.shared "arr-api-keys" "arr-api-keys");
        sonarrRadarrKeyEnv =
          map
            (key: {
              name = key;
              valueFrom.secretKeyRef = {
                name = "arr-api-keys";
                inherit key;
              };
            })
            [
              "SONARR_API_KEY"
              "RADARR_API_KEY"
            ];
      };

      applications.seerr = {
        templates.garageObjectStore."${objectStoreName}" = {
          inherit namespace;
          # Migrated off the failing NFS-backed `garage` cluster onto the
          # operator-managed `garage-backup` cluster (its yarr bucket/key are
          # provisioned and the creds are reflected as yarr-s3-secret-key).
          awsDefaultRegion = "backup";
          destinationPath = "s3://yarr/backups";
          endpointUrl = "http://garage-backup.garage-operator.svc.cluster.local:3900";
          S3Credentials = {
            accessKeyId = {
              name = "yarr-s3-secret-key";
              key = "MINIO_ACCESS_KEY_ID";
            };
            secretAccessKey = {
              name = "yarr-s3-secret-key";
              key = "MINIO_SECRET_ACCESS_KEY";
            };
          };
        };

        resources.namespaces.yarr = {
          metadata = {
            name = namespace;
            labels.name = namespace;
          };
        };

        # HOM-138: never both instances on one node (the migration rolls the
        # cluster anyway).
        resources.clusters.${db-cluster-name}.spec = {
          affinity.podAntiAffinityType = "required";
          priorityClassName = "platform-critical"; # HOM-77: pinned to its nodes, so it must get its room back there
        };

        templates.cnpg-database-cluster.yarr-2 = {
          inherit namespace;
          overrideObjectStore = objectStoreName;
          # HOM-138: off Longhorn strict-local.
          storageClass = "local-path-cnpg";
          cluster = {
            spec = {
              # HOM-225: 18.1 carried 18 Critical CVEs (Trivy), 18.7 one. A minor
              # update: same data directory, CNPG rolls it in place.
              imageName = "ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie@sha256:219bfbb7aba55a5bb19af7e4969aed6c8c88d1b6e86439a38df66ff3ce84fdcd";

              # Two instances (was 3; user decision 2026-12-01): the *arr apps
              # and seerr, 8 databases, 1.3 GB in total. primaryUpdateMethod
              # stays at CNPG's default (restart): a rolling update restarts the
              # primary in place, a few seconds for these databases, and it
              # stays on its node instead of moving to the one standby.
              instances = 2;

              # HOM-52: 7-day usage per instance (VictoriaMetrics): memory p95
              # 281 Mi / max 306 Mi, CPU p90 0.091 cores. Request keeps the
              # instances out of BestEffort and is >= shared_buffers (128 MB,
              # the template default); the 1Gi limit bounds a runaway query
              # (an OOM kill of the primary is a failover). No CPU limit.
              resources = {
                requests = {
                  cpu = "100m";
                  memory = "336Mi";
                };
                limits.memory = "1Gi";
              };

              # Previously unset, so these inherited the template's 1Gi default while
              # the live PVCs had been expanded to 10Gi out of band. Pinned to the
              # real sizes, with WAL raised to 20Gi: archiving to the dead `garage`
              # cluster filled the 10Gi WAL volumes completely, which blocks
              # PostgreSQL startup and leaves no room to drain the backlog.
              storage.size = "10Gi";
              walStorage.size = "20Gi";

              plugins = [
                {
                  isWALArchiver = true;
                  parameters.barmanObjectName = objectStoreName;
                }
              ];

              bootstrap.recovery.source = "origin";

              managed.roles = [
                {
                  name = "seerr";
                  ensure = "present";
                  comment = "Seerr User";
                  login = true;
                  superuser = false;
                  passwordSecret.name = "pg-seerr-password";
                }

                {
                  name = "prowlarr";
                  ensure = "present";
                  comment = "Prowlarr User";
                  login = true;
                  superuser = false;
                  passwordSecret.name = "pg-prowlarr-password";
                }
                {
                  name = "sonarr";
                  ensure = "present";
                  comment = "Sonarr User";
                  login = true;
                  superuser = false;
                  passwordSecret.name = "pg-sonarr-password";
                }

                {
                  name = "radarr";
                  ensure = "present";
                  comment = "Radarr User";
                  login = true;
                  superuser = false;
                  passwordSecret.name = "pg-radarr-password";
                }

                {
                  name = "lidarr";
                  ensure = "present";
                  comment = "Lidarr User";
                  login = true;
                  superuser = false;
                  passwordSecret.name = "pg-lidarr-password";
                }

                {
                  name = "bazarr";
                  ensure = "present";
                  comment = "Bazarr User";
                  login = true;
                  superuser = false;
                  passwordSecret.name = "pg-bazarr-password";
                }

                {
                  name = "chaptarr";
                  ensure = "present";
                  comment = "Chaptarr User";
                  login = true;
                  superuser = false;
                  passwordSecret.name = "pg-chaptarr-password";
                }
              ];

              externalClusters = [
                {
                  plugin = {
                    parameters = {
                      barmanObjectName = objectStoreName;
                      serverName = "pg-yarr-1";
                    };
                  };
                }
              ];
            };
          };

          databases = [
            {
              name = "db-seerr";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "seerr";
                owner = "seerr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-prowlarr";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "prowlarr";
                owner = "prowlarr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-prowlarr-logs";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "prowlarr-logs";
                owner = "prowlarr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-sonarr";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "sonarr";
                owner = "sonarr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-sonarr-logs";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "sonarr-logs";
                owner = "sonarr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-radarr";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "radarr";
                owner = "radarr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-radarr-logs";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "radarr-logs";
                owner = "radarr";
                cluster.name = "${db-cluster-name}";
              };
            }
            {
              name = "db-lidarr";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "lidarr";
                owner = "lidarr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-lidarr-logs";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "lidarr-logs";
                owner = "lidarr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-bazarr";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "bazarr";
                owner = "bazarr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-chaptarr";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "chaptarr";
                owner = "chaptarr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-chaptarr-logs";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "chaptarr-logs";
                owner = "chaptarr";
                cluster.name = "${db-cluster-name}";
              };
            }

            {
              name = "db-chaptarr-cache";

              metadata = {
                annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false";
                };
              };
              spec = {
                name = "chaptarr-cache";
                owner = "chaptarr";
                cluster.name = "${db-cluster-name}";
              };
            }
          ];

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

      garage.keys.yarr = {
        cluster = "backup";
        accessKeyId = "GK6adc6f6fe57006d8d449d3ec";
        secret = {
          namespace = "yarr";
          application = "seerr";
        };
      };
    };
}
