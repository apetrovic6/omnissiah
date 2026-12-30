{ ... }: {
  nixidy.envs.prod.apps.harbor =
    {
      charts,
      config,
      lib,
      vars,
      ...
    }:
    let
      namespace = "harbor";
      domain = config.noosphere.domain;
      db-cluster-name = "pg-harbor-rev2";
      objectStoreName = "harbor-object-store";
    in
    {
      imports = [
        ../../../_modules/templates/garage-object-store.nix
        ../../../_modules/templates/database-template.nix
      ];

      applications.harbor =
        let
          storageClass = "longhorn";
          # Switched off (HOM-349): nothing uses Harbor any more. Images, keys,
          # volumes and the database stay until the owner decides about the
          # stored images; 1 turns it on again.
          #
          # The database keeps running, and its backups with it. Don't hibernate
          # it: ArgoCD reports a hibernated Cluster as Suspended and would wait
          # for it in its early sync wave on every sync.
          replicas = 0;
        in
        {
          inherit namespace;
          createNamespace = true;

          resources.deployments.harbor-core.metadata.annotations."glance/hide" = "true";
          # The chart has no replica count for its own Redis.
          resources.statefulSets.harbor-redis.spec.replicas = lib.mkForce replicas;

          sopsSecrets = [
            "harbor-admin-password-secret"
            "harbor-secret-secret-key"
            "harbor-job-service-secret"
            "harbor-registry-http-secret"
            "harbor-registry-credentials-secret"
            "harbor-redis-password-secret"
            "pg-harbor-postgres-secret"
            "harbor-core-secret"
          ];

          # Harbor's Ingress is written out here. The chart is set to
          # `expose.type = "clusterIP"` below and renders none: declaring the Ingress
          # through the chart's own ingress values caused problems. Keep it this way;
          # `ingresses.<name>` does not fit either, since this one routes several paths.
          yamls = [
            ''
              apiVersion: networking.k8s.io/v1
              kind: Ingress
              metadata:
                name: harbor
                namespace: harbor
                annotations:
                  cert-manager.io/cluster-issuer: letsencrypt-cloudflare
                  traefik.ingress.kubernetes.io/router.entrypoints: websecure
                  traefik.ingress.kubernetes.io/router.tls: "true"
                  glance/name: Harbor
                  glance/icon: di:harbor
                  glance/url: https://harbor.${domain}
                  glance/description: Registry
                  glance/id: harbor
                  glance/parent: harbor
                  category: platform
              spec:
                ingressClassName: traefik
                tls:
                  - hosts:
                      - harbor.noosphere.uk
                    secretName: harbor-tls
                rules:
                  - host: harbor.noosphere.uk
                    http:
                      paths:
                        - path: /api/
                          pathType: Prefix
                          backend:
                            service:
                              name: harbor-core
                              port:
                                number: 80
                        - path: /service/
                          pathType: Prefix
                          backend:
                            service:
                              name: harbor-core
                              port:
                                number: 80
                        - path: /v2/
                          pathType: Prefix
                          backend:
                            service:
                              name: harbor-core
                              port:
                                number: 80
                        - path: /chartrepo/
                          pathType: Prefix
                          backend:
                            service:
                              name: harbor-core
                              port:
                                number: 80
                        - path: /c/
                          pathType: Prefix
                          backend:
                            service:
                              name: harbor-core
                              port:
                                number: 80
                        - path: /
                          pathType: Prefix
                          backend:
                            service:
                              name: harbor-portal
                              port:
                                number: 80
            ''
            ''
              apiVersion: cert-manager.io/v1
              kind: Issuer
              metadata:
                name: harbor-token-issuer
                namespace: harbor
              spec:
                selfSigned: {}
              ---
              apiVersion: cert-manager.io/v1
              kind: Certificate
              metadata:
                name: harbor-token-cert
                namespace: harbor
              spec:
                secretName: harbor-core-svc-tls
                commonName: harbor-token
                privateKey:
                  algorithm: RSA
                  size: 4096
                  encoding: PKCS1
                issuerRef:
                  name: harbor-token-issuer
                  kind: Issuer
            ''
          ];
          helm.releases.harbor = {
            chart = charts.goharbor.harbor;

            values = {
              expose = {
                type = "clusterIP";
                tls = {
                  enabled = false;
                  # certSource = "secret";
                  # secret.secretName = "harbor-tls";
                };

                clusterIP = {
                  name = "harbor";
                  port.httpPort = 80;

                  annotations = {
                    "glance/hide" = "true";
                  };
                };

                ingress = {
                  hosts = {
                    core = "harbor.${domain}";
                  };

                  controller = "default";
                  className = "traefik";
                  annotations = {
                    "glance/hide" = "true";
                  };

                  # route = {
                  #   hosts = [
                  #     {
                  #       name = "harbor.${domain}";
                  #       tls = true;
                  #       tlsSecret = "harbor-tls";
                  #     }

                  #     {
                  #       name = "notary.${domain}";
                  #       tls = true;
                  #       tlsSecret = "harbor-tls";
                  #     }
                  #   ];
                  # };
                };
              };

              externalURL = "https://harbor.${domain}";

              # Applies only to the deployments with volumes (jobservice, registry).
              # The jobservice job-log PVC is RWO, so under the chart's default
              # RollingUpdate a new pod scheduled to another node can never attach
              # it while the old pod holds it, and the old pod is only removed once
              # the new one is Ready. That deadlocked the v2.15.4 rollout for 10 days
              # (2026-10-24). Recreate stops the old pod first: a few seconds of
              # jobservice downtime per rollout.
              updateStrategy.type = "Recreate";

              persistence = {
                persistentVolumeClaim = {
                  registry = {
                    inherit storageClass;
                    size = "20Gi";
                  };

                  jobservice.jobLog = {
                    inherit storageClass;
                    size = "1Gi";
                  };

                  database = {
                    inherit storageClass;
                    size = "5Gi";
                  };

                  redis = {
                    inherit storageClass;
                    size = "1Gi";
                  };

                  trivy = {
                    inherit storageClass;
                    size = "5Gi";
                  };
                };

                imageChartStorage = {
                  type = "s3";
                  s3 = {
                    existingSecret = "harbor-main-s3-secret-key";
                    region = "main";
                    regionendpoint = "http://garage-main.garage-operator.svc.cluster.local:3900";
                    bucket = "harbor";
                  };

                  # Disable redirects - proxy blobs through Harbor instead of redirecting to S3
                  # This allows external clients to pull images without accessing Garage directly
                  disableredirect = true;
                };
              };

              existingSecretAdminPassword = "harbor-admin-password-secret";
              existingSecretAdminPasswordKey = "HARBOR_ADMIN_PASSWORD";
              existingSecretSecretKey = "harbor-secret-secret-key";

              internalTLS.enabled = false;

              # HOM-52: 7-day usage (VictoriaMetrics), per container. Requests
              # take every Harbor component out of BestEffort so the
              # descheduler's evictions stick; no CPU limits.
              # trivy: p99 155Mi (HOM-141); the chart asks 512Mi. Limit stays 1Gi.
              trivy.resources.requests.memory = "192Mi";
              exporter.resources.requests = {
                # mem p95 38.6 Mi / max 38.6 Mi, cpu p90 0.0014
                cpu = "5m";
                memory = "48Mi";
              };
              jobservice.resources.requests = {
                # mem p95 32.4 Mi / max 48.0 Mi, cpu p90 0.0087
                cpu = "10m";
                memory = "48Mi";
              };
              nginx.resources.requests = {
                # mem p95 11.6 Mi / max 11.7 Mi, cpu p90 0.00007
                cpu = "5m";
                memory = "16Mi";
              };
              portal.resources.requests = {
                # mem p95 11.9 Mi / max 11.9 Mi, cpu p90 0.0001
                cpu = "5m";
                memory = "16Mi";
              };
              redis.internal.resources.requests = {
                # mem p95 10.3 Mi / max 10.7 Mi, cpu p90 0.0043
                cpu = "5m";
                memory = "16Mi";
              };
              registry.registry.resources.requests = {
                # mem p95 30.0 Mi / max 95.9 Mi, cpu p90 0.0016
                cpu = "5m";
                memory = "48Mi";
              };
              registry.controller.resources.requests = {
                # mem p95 30.5 Mi / max 31.6 Mi, cpu p90 0.0003
                cpu = "5m";
                memory = "48Mi";
              };

              # HOM-77 PR 3b: platform (Never) on every Harbor component.
              # Chart 1.20.0 per-component priorityClassName; redis/database
              # nest it under .internal. database is external (CNPG), so only
              # redis.internal is set. core's is inside its let-block below.
              # Merge with CI idle.
              jobservice.priorityClassName = "platform";
              jobservice.replicas = replicas;
              registry.priorityClassName = "platform";
              registry.replicas = replicas;
              nginx.priorityClassName = "platform";
              nginx.replicas = replicas;
              portal.priorityClassName = "platform";
              portal.replicas = replicas;
              exporter.priorityClassName = "platform";
              exporter.replicas = replicas;
              trivy.priorityClassName = "platform";
              trivy.replicas = replicas;
              redis.internal.priorityClassName = "platform";

              core =
                let
                  harborCoreSecret = "harbor-core-secret";
                in
                {
                  # HOM-77 PR 3b: platform (Never); chart 1.20.0 core.priorityClassName.
                  priorityClassName = "platform";
                  inherit replicas;
                  # mem p95 97.3 Mi / max 97.3 Mi, cpu p90 0.0091
                  resources.requests = {
                    cpu = "10m";
                    memory = "112Mi";
                  };

                  # OIDC config. The secret is rendered and owned by OpenTofu
                  # (modules/taghmata/_tofunix/pharos/clients.nix) so the
                  # Pocket ID client secret is never copied by hand.
                  extraEnvVars = [
                    {
                      name = "CONFIG_OVERWRITE_JSON";
                      valueFrom.secretKeyRef = {
                        name = "harbor-oidc";
                        key = "CONFIG_OVERWRITE_JSON";
                      };
                    }
                  ];
                  existingSecret = harborCoreSecret;
                  existingXsrfSecret = harborCoreSecret;
                  secretName = "harbor-core-svc-tls";
                  existingXsrfSecretKey = "CSRF_KEY";
                };

              jobservice = {
                existingSecret = "harbor-job-service-secret";
                existingSecretKey = "JOBSERVICE_SECRET";
              };

              registry = {
                existingSecret = "harbor-registry-http-secret";
                existingSecretKey = "REGISTRY_HTTP_SECRET";

                credentials = {
                  username = "harbor";
                  existingSecret = "harbor-registry-credentials-secret";
                };
              };

              redis.external.existingSecret = "harbor-redis-password-secret";

              database = {
                type = "external";
                external = {
                  host = "${db-cluster-name}-rw";
                  port = "5432";
                  username = "harbor";
                  existingSecret = "pg-harbor-postgres-secret";
                  coreDatabase = "registry";
                };
              };

              # Retain the endpoint; the app is not part of the VM scrape set.
              metrics.enabled = true;
            };
          };

          templates.garageObjectStore.${objectStoreName} = {
            inherit namespace;
            # Migrated off the failing NFS-backed `garage` cluster onto the
            # operator-managed `garage-backup` cluster (its harbor-backup bucket/key
            # are provisioned and the creds are reflected as
            # harbor-backup-s3-secret-key).
            awsDefaultRegion = "backup";
            destinationPath = "s3://harbor-backup/backups";
            endpointUrl = "http://garage-backup.garage-operator.svc.cluster.local:3900";
            S3Credentials = {
              accessKeyId = {
                name = "harbor-backup-s3-secret-key";
                key = "MINIO_ACCESS_KEY_ID";
              };
              secretAccessKey = {
                name = "harbor-backup-s3-secret-key";
                key = "MINIO_SECRET_ACCESS_KEY";
              };
            };
          };

          templates.cnpg-database-cluster.harbor-rev2 = {
            inherit namespace;
            overrideObjectStore = objectStoreName;
            # The one cluster HOM-138 did not move: Harbor is being retired
            # (HOM-121).
            storageClass = "longhorn-cnpg-strict-local";

            cluster = {
              annotations = {
                # NOTE: do NOT annotate the Cluster as an argocd PreSync hook.
                # ArgoCD's default hook-delete-policy (BeforeHookCreation) deletes
                # and recreates hook resources on every sync, which wipes the
                # database (this destroyed pg-harbor-rev1 on 2026-09-24).
                "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
                "argocd.argoproj.io/sync-wave" = "-10";
              };

              spec = {
                # Two instances (was 3; user decision 2026-12-03). The DBs are
                # small (app 8 MB, registry 28 MB), but Harbor also holds
                # pilot's CI-published images, which nothing else can serve:
                # with one instance on strict-local storage, losing its node
                # would stop Harbor until the node returns or a barman
                # restore. A standby on another node lets CNPG fail over
                # within ~30 s. (The pull-through cache alone would not need
                # it: containerd falls back to upstream when Harbor is down.)
                instances = 2;

                # HOM-52: 7-day usage per instance (VictoriaMetrics): memory p95
                # 138 Mi / max 167 Mi, CPU p90 0.035 cores. Request keeps the
                # instances out of BestEffort and is >= shared_buffers (128 MB,
                # the template default); the 1Gi limit bounds a runaway query
                # (an OOM kill of the primary is a failover). No CPU limit.
                resources = {
                  requests = {
                    cpu = "40m";
                    memory = "160Mi";
                  };
                  limits.memory = "1Gi";
                };

                storage = {
                  size = "20Gi";
                };

                walStorage = {
                  size = "20Gi";
                };

                plugins = [
                  {
                    isWALArchiver = true;
                    parameters.barmanObjectName = objectStoreName;
                  }
                ];

                # Restored 2026-09-26 via PITR after the PreSync-hook wipe:
                # base backup 20260924T000203 + WAL replay to 2026-09-24 16:35Z,
                # recovered FROM serverName pg-harbor-rev1 INTO the new cluster
                # pg-harbor-rev2 (restoring into the same non-empty archive trips
                # barman's "Expected empty archive" safety check).
                # Current backups/WALs live under s3://harbor-backup/backups/pg-harbor-rev2/.
                # For a future restore, re-enable something like:
                #
                # bootstrap.recovery = {
                #   source = "origin";
                #   # backupID = "<id from s3://harbor-backup/backups/pg-harbor-rev2/base/>";
                #   # targetTime = "<PITR target, ISO8601 with tz>";
                # };
                # externalClusters = [
                #   {
                #     plugin.parameters = {
                #       barmanObjectName = objectStoreName;
                #       serverName = "pg-harbor-rev2";
                #     };
                #   }
                # ];

                managed.roles = [
                  {
                    name = "harbor";
                    ensure = "present";
                    comment = "Harbor User";
                    login = true;
                    superuser = false;
                    passwordSecret.name = "pg-harbor-postgres-secret";
                  }
                ];
              };
            };

            databases = [
              {
                name = "registry";
                metadata.annotations = {
                  # NOTE: no PreSync hook here either, see the Cluster note above.
                  "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
                  "argocd.argoproj.io/sync-wave" = "-10";
                };
                spec = {
                  name = "registry";
                  owner = "harbor";
                  cluster.name = db-cluster-name;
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

      # Named `harbor-backup` for the same reason as `forgejo-backup`: garage-main
      # already owns a `harbor` bucket/key pair (registry blobs) in this namespace.
      garage.keys.harbor-backup = {
        cluster = "backup";
        accessKeyId = "GKce03098cba9030d28869c3e3";
        secret.namespace = "harbor";
      };

      # Harbor's registry chart reads its S3 credentials from a plain
      # `existingSecret`, so the key names here must be exactly what the
      # chart looks for -- not the operator's default access-key-id /
      # secret-access-key -- and the Secret is written into this namespace.
      garage.keys.harbor = {
        cluster = "main";
        accessKeyId = "GKe7c87c70d3fd67b34ff038e1";
        secret = {
          name = "harbor-main-s3-secret-key";
          namespace = "harbor";
          accessKeyIdKey = "REGISTRY_STORAGE_S3_ACCESSKEY";
          secretAccessKeyKey = "REGISTRY_STORAGE_S3_SECRETKEY";
        };
      };
    };
}
