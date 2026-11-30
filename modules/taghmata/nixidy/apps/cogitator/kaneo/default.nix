# Kaneo, the project/task tracker, from its official chart (usekaneo/kaneo).
# It moved here from a podman container on cerberus (machines/cerberus/kaneo.nix).
# The README section "Kaneo on the cluster" has the cutover runbook.
#
# - Database: CNPG pg-kaneo, which replaces the `kaneo` database in cerberus' Postgres. Its data
#   was moved with pg_dump/pg_restore, so the cluster bootstraps empty.
# - AUTH_SECRET: the SopsSecret kaneo-auth, holding the same value cerberus had
#   (reliquary/kaneo). The var must exist before a render.
# - Uploads: the existing bucket `kaneo` on garage-main, with the existing imported key
#   (garage.keys.kaneo below), until cerberus no longer runs Kaneo.
# - Host: kaneo.noosphere.uk. After the cutover, cerberus answers the old kaneo.ugalabugala.org
#   with an uncached 307 to it, until the user confirms Kaneo works here.
#
# The chart's own Ingress and bundled Postgres are off. The Ingress comes from the repo helper.
{ self, ... }: {
  nixidy.envs.prod.apps.kaneo =
    {
      charts,
      config,
      cartographa,
      lib,
      ...
    }:
    let
      namespace = "kaneo";
      domain = config.noosphere.domain;
      host = "kaneo.${domain}";
      # The CNPG template names the cluster `pg-${instance}`.
      db-cluster-instance = "kaneo";
      db-cluster-name = "pg-${db-cluster-instance}";
      objectStoreName = "kaneo-object-store";

      # fullnameOverride `kaneo`: the chart names the Deployment `kaneo` and the Service
      # `<fullname>-kaneo`.
      service = "kaneo-kaneo";
      port = 5173;

      # The operator writes the imported key pair to this Secret, and reflector copies it here.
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

      s3SecretRef = key: {
        valueFrom.secretKeyRef = {
          name = s3Secret;
          inherit key;
        };
      };

      # Uploads are presigned PUTs issued to the browser, so the bucket must allow Kaneo's
      # origin. Both origins, the same list cerberus' kaneo-s3-cors.service applies: each side
      # replaces the whole policy, so they must agree until cerberus' kaneo.nix goes.
      corsConfig = {
        CORSRules = [
          {
            AllowedHeaders = [ "*" ];
            AllowedMethods = [
              "GET"
              "PUT"
              "HEAD"
            ];
            AllowedOrigins = [
              "https://${host}"
              "https://kaneo.${cartographa.lab.domain}"
            ];
            ExposeHeaders = [ "ETag" ];
            MaxAgeSeconds = 3000;
          }
        ];
      };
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
              lib.recursiveUpdate object { spec.template.spec.automountServiceAccountToken = false; }
            else
              object
          );

          values = {
            fullnameOverride = "kaneo";

            # 0 until the database has been restored (the README runbook). The app would
            # otherwise migrate the empty database first, and the restore would collide with that.
            # The count only ever changes in Git, never with `kubectl scale`: the app auto-syncs
            # every new master revision, so a manual scale does not hold.
            replicaCount = 0;

            # Bundled postgres:16-alpine; CNPG instead.
            postgresql.enabled = false;

            kaneo = {
              # The version cerberus runs, so the restored database needs no migration and a
              # rollback to cerberus needs no schema change. 2.50.0, the chart's appVersion, is
              # a separate change.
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
          glance = {
            name = "Kaneo";
            # dashboard-icons (di:) has no Kaneo; selfh.st (sh:) does.
            icon = "sh:kaneo";
            description = "Projects and tasks";
            category = "productivity";
          };
        };

        # The GarageBucket CRD has no CORS field, so the policy goes in over the S3 API
        # (Garage implements PutBucketCors). This replaces cerberus' kaneo-s3-cors.service.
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
                  # docker.io, so it comes through the Harbor mirror. The entrypoint is `aws`.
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

        # With the barman plugin, retention belongs on the ObjectStore. The template's
        # Cluster-level `backup.retentionPolicy` is ignored, and no other store sets this yet.
        resources.objectStores.${objectStoreName}.spec.retentionPolicy = "30d";

        templates.cnpg-database-cluster.${db-cluster-instance} = {
          inherit namespace;
          overrideObjectStore = objectStoreName;
          cluster.spec = {
            # 13 MB of data. A primary and one standby, so a rolling update is a switchover.
            instances = 2;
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
        # - failoverDelay 30 s, so a short gap in the operator's status calls is not a failover.
        # - switchover: a rolling update promotes the up-to-date standby.
        resources.clusters.${db-cluster-name}.spec = {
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

      # The upload bucket and its key, rendered into the garage-operator application (see
      # _modules/garage-keys.nix). The key pair is still imported from the clan var cerberus
      # uses (reliquary/kaneo). The operator also writes it to kaneo-s3-secret-key, which
      # reflector copies here. The key owns the bucket, which authorises PutBucketCors.
      garage.keys.kaneo = {
        cluster = "main";
        importSecret = "kaneo-s3-import";
        secret.namespace = namespace;
      };

      # CNPG backups. Not `kaneo`: that bucket name is already taken on garage-main, by the
      # uploads, and bucket names are unique across both clusters in garage.keys.
      garage.keys.kaneo-backup = {
        cluster = "backup";
        secret.namespace = namespace;
      };
    };

  perSystem =
    { pkgs, ... }:
    let
      kubelib = self.inputs.nixhelm.inputs.nix-kube-generators.lib { inherit pkgs; };
    in
    {
      # nixhelm has usekaneo/kaneo upstream (charts/usekaneo/kaneo), but only after the revision
      # this flake locks (fa42a8bf). This is the same downloadHelmChart call with the same
      # repo, chart, version and chartHash as that entry, so it is the same store path. The
      # nixhelm bump that brings it in deletes this block, and the render does not change.
      nixidy.charts."usekaneo/kaneo" = kubelib.downloadHelmChart {
        repo = "oci://ghcr.io/usekaneo/charts";
        chart = "kaneo";
        version = "2.50.0";
        chartHash = "sha256-6pKWQNqi2Fdvi6TEAaxpBQj4uD9ZO3KrvCEEktahOxU=";
      };
    };
}
