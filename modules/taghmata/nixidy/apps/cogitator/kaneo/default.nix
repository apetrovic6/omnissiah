# Kaneo, the project/task tracker, from its official chart (usekaneo/kaneo).
# The Cerberus deployment is retired. See docs/manual.md "Kaneo on the cluster".
# PostgreSQL is CNPG pg-kaneo; the existing Better Auth and Garage upload
# credentials stay in use. The old lab hostname remains an uncached 307.
#
# The chart's own Ingress and bundled Postgres are off. The Ingress comes from the repo helper.
{ self, ... }: {
  nixidy.envs.prod.apps.kaneo =
    {
      charts,
      config,
      lib,
      ...
    }:
    let
      namespace = "kaneo";
      domain = config.noosphere.domain;
      host = "kaneo.${domain}";
      pve2Pool = import ../../_pve2-pool.nix;
      # The CNPG template names the cluster `pg-${instance}`.
      db-cluster-instance = "kaneo";
      db-cluster-name = "pg-${db-cluster-instance}";
      objectStoreName = "kaneo-object-store";

      # fullnameOverride `kaneo`: the chart names the Deployment `kaneo` and the Service
      # `<fullname>-kaneo`.
      service = "kaneo-kaneo";
      port = 5173;

      # The native GarageKey kaneo/kaneo writes this Secret (HOM-107; docs/manual.md "Garage keys").
      s3Secret = "kaneo-s3-secret-key";
      s3Bucket = "kaneo";
      s3Region = "main";
      # Kaneo hands the browser presigned URLs, so it must use the PUBLIC hostname. Blocky and
      # CoreDNS resolve it to the Traefik VIP, which kube-proxy routes inside the cluster.
      s3PublicEndpoint = "https://s3.main.garage.${domain}";
      # The CORS Job only talks to the S3 API itself, so it stays in the cluster.
      s3InternalEndpoint = "http://garage-main.garage-operator.svc.cluster.local:3900";

      # Modern AWS SDKs send checksum trailers that Garage rejects. Same workaround as
      # _modules/templates/garage-object-store.nix. The JS SDK v3 and the aws CLI honour these.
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

      oidcSecretRef = name: key: {
        inherit name;
        valueFrom.secretKeyRef = {
          name = "kaneo-oidc";
          inherit key;
        };
      };
      s3SecretRef = key: {
        valueFrom.secretKeyRef = {
          name = s3Secret;
          inherit key;
        };
      };

      # Garage joins all AllowedOrigins in a matching rule into one header.
      # Only the serving origin needs CORS; the old host serves a redirect.
      corsConfig.CORSRules = [
        {
          AllowedHeaders = [ "*" ];
          AllowedMethods = [
            "GET"
            "PUT"
            "HEAD"
          ];
          AllowedOrigins = [ "https://${host}" ];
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

      applications.kaneo = {
        inherit namespace;
        createNamespace = true;

        sopsSecrets = [ "kaneo-auth" ];

        helm.releases.kaneo = {
          chart = charts.usekaneo.kaneo;

          # Kaneo does not talk to the Kubernetes API. The chart has no value for this.
          transformer = map (
            object:
            if object.kind == "Deployment" then
              lib.recursiveUpdate object {
                spec.template.spec = {
                  automountServiceAccountToken = false;
                  # The chart has no priorityClassName value; patch the pod spec.
                  priorityClassName = "best-effort-apps";
                };
              }
            else
              object
          );

          values = {
            fullnameOverride = "kaneo";
            inherit (pve2Pool) tolerations affinity;

            # Change in Git: ArgoCD auto-syncs every master revision.
            replicaCount = 1;

            # Bundled postgres:16-alpine; CNPG instead.
            postgresql.enabled = false;

            kaneo = {
              # Keep the migrated schema version; upgrades are separate.
              image.tag = "2.48.0";

              env = {
                clientUrl = "https://${host}";
                # The chart means to default this to clientUrl, but its own default `[]` is a
                # list, so it renders CORS_ORIGINS="". Kaneo treats "" as unset today (it falls
                # back to KANEO_CLIENT_URL); set it explicitly anyway.
                corsOrigins = [ "https://${host}" ];
                # Same AUTH_SECRET as on cerberus (reliquary/kaneo).
                existingSecret = {
                  enabled = true;
                  name = "kaneo-auth";
                  key = "auth-secret";
                };
                # CNPG's generated connection string.
                database.external = {
                  enabled = true;
                  existingSecret = {
                    enabled = true;
                    name = "${db-cluster-name}-app";
                    passwordKey = "uri";
                  };
                };
                # Registration stays open, as on cerberus. The chart renders it explicitly.
                disableRegistration = false;
              };

              extraEnv = [
                {
                  name = "S3_ENDPOINT";
                  value = s3PublicEndpoint;
                }
                {
                  name = "S3_BUCKET";
                  value = s3Bucket;
                }
                {
                  name = "S3_REGION";
                  value = s3Region;
                }
                {
                  name = "S3_FORCE_PATH_STYLE";
                  value = "true";
                }
                ({ name = "S3_ACCESS_KEY_ID"; } // s3SecretRef "MINIO_ACCESS_KEY_ID")
                ({ name = "S3_SECRET_ACCESS_KEY"; } // s3SecretRef "MINIO_SECRET_ACCESS_KEY")

                # Pocket ID, next to Kaneo's own accounts. tofu writes the Secret
                # (_tofunix/pharos/clients.nix); until its first apply the new pod waits
                # in CreateContainerConfigError and the old one keeps serving.
                # An existing account is linked only if Kaneo has its email as verified
                # (docs/manual.md "Kaneo on the cluster").
                {
                  name = "CUSTOM_OAUTH_NAME";
                  value = "Pocket ID";
                }
                {
                  name = "CUSTOM_OAUTH_DISCOVERY_URL";
                  value = "https://id.${domain}/.well-known/openid-configuration";
                }
                {
                  name = "CUSTOM_OAUTH_SCOPES";
                  value = "openid,profile,email";
                }
                (oidcSecretRef "CUSTOM_OAUTH_CLIENT_ID" "client-id")
                (oidcSecretRef "CUSTOM_OAUTH_CLIENT_SECRET" "client-secret")

                # Anonymous sign-in is on by default upstream.
                {
                  name = "DISABLE_GUEST_ACCESS";
                  value = "true";
                }

                # The Gitea/Forgejo integration routes every outbound call through
                # assertPublicDestination(), which rejects private addresses.
                # forge.ugalabugala.org is 192.168.1.105, so without this the integration fails
                # with "Invalid Gitea token or could not reach instance." before any request
                # leaves the pod. It re-opens the SSRF surface the check guards. That is
                # acceptable here: Kaneo is LAN/VPN only, and only workspace admins can set an
                # integration URL.
                {
                  name = "KANEO_ALLOW_PRIVATE_WEBHOOK_DESTINATIONS";
                  value = "true";
                }
              ]
              ++ awsChecksumEnv;

              # About 240 MiB resident on cerberus, idle CPU. No CPU limit.
              resources = {
                requests = {
                  cpu = "50m";
                  memory = "256Mi";
                };
                limits.memory = "768Mi";
              };
            };

            # The repo helper below instead (cert-manager, Glance).
            ingress.enabled = false;
          };
        };

        # LAN/VPN only, like every *.noosphere.uk name (Blocky; on the VPN, the newt resource
        # `noosphere`). Deliberately not in the Pangolin blueprint, as on cerberus.
        ingresses.kaneo = {
          inherit
            namespace
            host
            service
            port
            ;
          tlsSecret = "kaneo-tls";
          auth.native = "Pocket ID, or Kaneo's own accounts (Better Auth)";
          glance = {
            name = "Kaneo";
            # dashboard-icons (di:) has no Kaneo; selfh.st does. glance-k8s
            # (v0.4.3, and still v0.5.9) resolves only the si: and di:
            # shorthands and renders `unknown icon shorthand "sh"` for sh:,
            # so the icon is given as a full URL.
            icon = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/kaneo.svg";
            description = "Projects and tasks";
            category = "productivity";
          };
        };

        # The GarageBucket CRD has no CORS field, so the policy goes in over the S3 API
        # (Garage implements PutBucketCors).
        # PutBucketCors is idempotent, and the hook re-applies it on every sync. It is a hook
        # on a Job, never on stateful resources (see the CNPG template). Until the reflected
        # Secret exists, the pod waits in CreateContainerConfigError, and the sync with it.
        resources.jobs.kaneo-s3-cors = {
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
                  # docker.io, so it comes through the registry mirror. The entrypoint is `aws`.
                  image = "amazon/aws-cli:2.42.7";
                  args = [
                    "--endpoint-url"
                    s3InternalEndpoint
                    "s3api"
                    "put-bucket-cors"
                    "--bucket"
                    s3Bucket
                    "--cors-configuration"
                    (builtins.toJSON corsConfig)
                  ];
                  env = [
                    ({ name = "AWS_ACCESS_KEY_ID"; } // s3SecretRef "MINIO_ACCESS_KEY_ID")
                    ({ name = "AWS_SECRET_ACCESS_KEY"; } // s3SecretRef "MINIO_SECRET_ACCESS_KEY")
                    {
                      name = "AWS_REGION";
                      value = s3Region;
                    }
                  ]
                  ++ awsChecksumEnv;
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

        # CNPG backups and WAL archiving to garage-backup.
        templates.garageObjectStore.${objectStoreName} = {
          inherit namespace;
          awsDefaultRegion = "backup";
          destinationPath = "s3://kaneo-backup/backups";
          endpointUrl = "http://garage-backup.garage-operator.svc.cluster.local:3900";
          S3Credentials = {
            accessKeyId = {
              name = "kaneo-backup-s3-secret-key";
              key = "MINIO_ACCESS_KEY_ID";
            };
            secretAccessKey = {
              name = "kaneo-backup-s3-secret-key";
              key = "MINIO_SECRET_ACCESS_KEY";
            };
          };
        };

        templates.cnpg-database-cluster.${db-cluster-instance} = {
          inherit namespace;
          overrideObjectStore = objectStoreName;
          # HOM-138: off Longhorn strict-local (rolled 2026-12-11).
          storageClass = "local-path-cnpg";
          cluster.spec = {
            # HOM-225: 18.1 carried 18 Critical CVEs (Trivy), 18.7 none (scan 2026-12-17). A minor
            # update: same data directory, CNPG rolls it in place.
            imageName = "ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie@sha256:219bfbb7aba55a5bb19af7e4969aed6c8c88d1b6e86439a38df66ff3ce84fdcd";
            # One copy, to free memory (HOM-349, owner's decision 2026-12-30): if its node dies,
            # the board is down until the node is back or the database is restored. The weekly
            # restore test proves that works (passed 2026-12-31, 2 minutes).
            # A PDB would only block draining that node.
            instances = 1;
            enablePDB = false;
            storage.size = "2Gi";
            walStorage.size = "2Gi";
            postgresql.parameters = {
              shared_buffers = "128MB";
              max_connections = "100";
              log_statement = "ddl";
            };
            plugins = [
              {
                isWALArchiver = true;
                parameters.barmanObjectName = objectStoreName;
              }
            ];
          };

          # Kaneo uses the default database `app`, owned by `app`.
          databases = [ ];

          backups = {
            scheduledBackups = [
              {
                metadata.namespace = namespace;
                spec = {
                  schedule = "0 0 2 * * *"; # 02:00 nightly
                  backupOwnerReference = "self";
                  immediate = true;
                };
              }
            ];
            onDemandBackups = [ ];
          };
        };

        # The ncps hardening from HOM-32 (#126, #128), scaled down. The template has no options
        # for these.
        # - Requests make the pods Burstable with a real CPU weight. CNPG's webhook rejects a
        #   memory request below shared_buffers (128MB).
        # - Liveness after about 60 s, so a starved instance is not killed.
        # - smartShutdownTimeout 10 s: pooled connections never disconnect by themselves.
        # - failoverDelay and switchover do nothing while there is one instance; kept for a
        #   return to two. A rolling update is now a short outage.
        resources.clusters.${db-cluster-name}.spec = {
          # HOM-77: pinned to one node, so it must get its room back there.
          priorityClassName = "platform-critical";
          # HOM-138: never two instances on one node.
          affinity.podAntiAffinityType = "required";
          resources = {
            requests = {
              cpu = "50m";
              memory = "256Mi";
            };
            limits.memory = "512Mi";
          };
          failoverDelay = 30;
          smartShutdownTimeout = 10;
          primaryUpdateMethod = "switchover";
          probes.liveness = {
            periodSeconds = 10;
            timeoutSeconds = 10;
            failureThreshold = 6;
          };
        };
      };

      # Native GarageKey in this namespace: it adopted the imported key ID and
      # writes kaneo-s3-secret-key here directly.
      garage.keys.kaneo = {
        cluster = "main";
        accessKeyId = "GK65aac6cd1500a4468698b8a9";
        secret.namespace = namespace;
      };

      # CNPG backups. Not `kaneo`: that bucket name is already taken on garage-main, by the
      # uploads, and bucket names are unique across both clusters in garage.keys.
      garage.keys.kaneo-backup = {
        cluster = "backup";
        accessKeyId = "GKf590701857883a592da8f421";
        secret.namespace = namespace;
      };
    };

}
