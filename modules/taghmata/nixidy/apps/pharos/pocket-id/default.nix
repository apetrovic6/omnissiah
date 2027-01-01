{ self, ... }:
let
  nixidy = self.inputs.nixidy;
in
{
  nixidy.envs.prod.apps.pocket-id =
    {
      charts,
      config,
      lib,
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

        sopsSecrets = [
          "pocket-id-encryption-key"
          # STATIC_API_KEY for tofunix (reliquary/pocket-id, HOM-230).
          "pocket-id-static-api-key"
        ];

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
          chart = charts.pocket-id.pocket-id;
          values = {
            appUrl = "https://id.${domain}";
            # HA (HOM-230): every app's login goes through Pocket ID. Two
            # replicas on different nodes (the chart spreads them by hostname)
            # share the database and reach each other on UDP 1414 with mTLS
            # keyed from ENCRYPTION_KEY. With more than one, the chart adds a
            # PodDisruptionBudget of maxUnavailable 1. Up to 3 need no
            # coordinator.
            replicaCount = 2;
            image.tag = "v3.4.0";

            env = {
              # Read the client IP from X-Forwarded-For only on requests from
              # the pod network, where the rke2-traefik pods are (they are not
              # hostNetwork). Traefik trusts no forwarded headers itself, so it
              # replaces whatever a client sends. "true" would trust any peer,
              # which the v3.4.0 chart and docs advise against.
              TRUST_PROXY = "10.42.0.0/16";
              FILE_BACKEND = "database";
              AUDIT_LOG_RETENTION_DAYS = "7";
              VERSION_CHECK_DISABLED = "true";
              ANALYTICS_DISABLED = "true";
              TZ = "Europe/Zagreb";
            };

            extraEnv = [
              {
                name = "DB_CONNECTION_STRING";
                valueFrom.secretKeyRef = {
                  name = "${db-cluster-name}-app";
                  key = "uri";
                };
              }
              {
                name = "ENCRYPTION_KEY";
                valueFrom.secretKeyRef = {
                  name = "pocket-id-encryption-key";
                  key = "encryption-key";
                };
              }
              # tofunix's credential: an admin key of no user that never
              # expires (_tofunix/conduits.nix reads the same var).
              {
                name = "STATIC_API_KEY";
                valueFrom.secretKeyRef = {
                  name = "pocket-id-static-api-key";
                  key = "STATIC_API_KEY";
                };
              }
            ];

            resources.requests = {
              cpu = "5m";
              memory = "48Mi";
            };

            # Env from a Secret is read once at start: a regenerated static
            # key must restart Pocket ID. The sops-encrypted var changes
            # exactly when the generator is regenerated.
            podAnnotations."checksum/static-api-key" = builtins.hashFile "sha256" (
              vars.shared "pocket-id-static-api-key" "pocket-id-static-api-key"
            );

            ingress = {
              enabled = true;
              className = "traefik";
              tlsSecretName = "pocket-id-tls";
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
            };
          };
        };

        # HOM-77: every login goes through it.
        resources.deployments.pocket-id.spec.template.spec.priorityClassName = "platform-critical";

        # The chart cannot pin a digest. Keep image.tag for Renovate and update
        # this digest alongside it when bumping Pocket ID.
        resources.deployments.pocket-id.spec.template.spec.containers.pocket-id.image =
          lib.mkForce "ghcr.io/pocket-id/pocket-id@sha256:a8ea109244b62dec1384f70715ba6a9b1a3a155f86c6bcf8792a08915f85611d";

        # Only Traefik reaches the HTTP port, so no other pod can hand Pocket
        # ID a forged X-Forwarded-For (TRUST_PROXY is the whole pod network),
        # and only the replicas reach each other's cluster port. Ingress
        # only: egress stays open for Postgres, the upgrade tool and FIDO
        # metadata downloads. Kubelet probes come from the node, which Calico
        # lets through, as for kanidm's policy of the same shape.
        resources.networkPolicies.pocket-id.spec =
          let
            pocketIdPods.matchLabels = {
              "app.kubernetes.io/name" = "pocket-id";
              "app.kubernetes.io/instance" = "pocket-id";
            };
          in
          {
            podSelector = pocketIdPods;
            policyTypes = [ "Ingress" ];
            ingress = [
              {
                from = [
                  {
                    namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "kube-system";
                    podSelector.matchLabels."app.kubernetes.io/name" = "rke2-traefik";
                  }
                ];
                ports = [
                  {
                    protocol = "TCP";
                    port = 1411;
                  }
                ];
              }
              {
                from = [ { podSelector = pocketIdPods; } ];
                ports = [
                  {
                    protocol = "UDP";
                    port = 1414;
                  }
                ];
              }
            ];
          };

        # The template has no option for these two.
        resources.clusters.pg-pocket-id.spec = {
          # HOM-138: never both instances on one node.
          affinity.podAntiAffinityType = "required";
          # HOM-349: every login needs this database, so other pods make room for
          # it, on a full node too.
          priorityClassName = "platform-critical";
        };
        templates.cnpg-database-cluster.pocket-id = {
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
              # Two instances (was 3; user decision 2026-12-01): every app's
              # login goes through Pocket ID, so it keeps a standby, but the
              # DB is 12 MB and one standby is enough.
              instances = 2;

              # HOM-225: 18.1 carried 18 Critical CVEs (Trivy), 18.7 none (scan
              # 2026-12-17). A minor update: same data directory, CNPG rolls it in place.
              imageName = "ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie@sha256:219bfbb7aba55a5bb19af7e4969aed6c8c88d1b6e86439a38df66ff3ce84fdcd";

              # Switchover, not CNPG's default restart: an in-place restart first
              # waits smartShutdownTimeout (180 s) for clients to leave, and pooled
              # connections never do; pg-pilot sat 3 min in that wait on
              # 2026-12-17. A switchover to the up-to-date standby takes seconds.
              primaryUpdateMethod = "switchover";

              # HOM-349: 14-day memory per instance, 2026-12-28: p95 169 Mi, max
              # 266 Mi (HOM-52 measured 130 / 146, hence the old 160Mi). The
              # request is >= shared_buffers (128 MB, the template default); the
              # 1Gi limit bounds a runaway query. CPU p90 0.043 cores, no limit.
              resources = {
                requests = {
                  cpu = "50m";
                  memory = "256Mi";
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
        accessKeyId = "GK19ff07aa5a331260156e67d7";
        secret.namespace = "pocket-id";
      };
    };

  perSystem =
    { pkgs, ... }:
    let
      nixidyLib = import "${nixidy}/lib" {
        inherit pkgs;
        kubelib = nixidy.inputs.nix-kube-generators;
      };
    in
    {
      nixidy.charts."pocket-id/pocket-id" = nixidyLib.helm.downloadHelmChart {
        repo = "oci://ghcr.io/pocket-id/charts";
        chart = "pocket-id";
        version = "3.4.0";
        # Recursive Nix hash of the unpacked chart, not the OCI layer digest.
        chartHash = "sha256-YDi/KTrcdzs5zoQLvShmTJ3AIoZEx7IKgMHz0Dt7/lI=";
      };
    };
}
