{ self, ... }: {
  nixidy.envs.prod.apps.ncps =
    {
      charts,
      lib,
      config,
      vars,
      ingressAnnotations,
      ...
    }:
    let
      namespace = "ncps";
      domain = config.noosphere.domain;
      # The CNPG template names the cluster `pg-${instance}`, so derive the name
      # rather than writing it out twice — the two drifted apart once already.
      db-cluster-instance = "ncps-rev1";
      db-cluster-name = "pg-${db-cluster-instance}";
      objectStoreName = "ncps-object-store";
      signingKeySecret = "ncps-signing-key";
      uploadAuth = "ncps-upload-auth";

      # CNPG's generated connection string, for every ncps container; see the
      # overrides near the end. mkForce because the chart already defines
      # CACHE_DATABASE_URL (pointing at its own secret's `database-url` key);
      # without it the two definitions conflict rather than the override winning.
      databaseURL = lib.mkForce {
        valueFrom.secretKeyRef = {
          name = "${db-cluster-name}-app";
          key = "uri";
        };
      };
      # ncps-redis (./_redis.nix) and HAProxy in front of it (./_redis-haproxy.nix).
      redis = {
        inherit namespace;
        redisName = "ncps-redis";
        clusterSize = 3;
        passwordSecret = "ncps-redis-password";
      };
    in
    {
      imports = [
        ../../../_modules/templates/database-template.nix
        ../../../_modules/templates/garage-object-store.nix
        (import ./_redis.nix {
          inherit (redis) namespace clusterSize passwordSecret;
          name = redis.redisName;
        })
        (import ./_redis-haproxy.nix redis)
      ];

      applications.ncps = {
        inherit namespace;
        createNamespace = true;

        # The RedisReplication in ./_redis.nix needs the CRD from the
        # redis-operator application. If ncps syncs first, that one apply fails
        # (no matches for kind) and an automated sync is not retried for the same
        # revision, so retry it here: 30 s, 1, 2, 4, 5 min, ~12 min in all. If
        # redis-operator still is not synced by then, sync ncps by hand after it.
        syncPolicy.retry = {
          limit = 5;
          backoff = {
            duration = "30s";
            factor = 2;
            maxDuration = "5m";
          };
        };

        sopsSecrets = [
          signingKeySecret
          uploadAuth
        ];

        yamls = [
          # The htpasswd line for /upload; see reliquary/ncps.
        ];

        # Only the Forgejo runners may reach /upload, where ncps takes PUTs. The
        # chart's Ingress serves everything else unauthenticated, as a cache must.
        # Traefik routes the longer rule first, so /upload always lands on this
        # Ingress and its basic auth, never on the chart's `/`.
        resources.middlewares.${uploadAuth}.spec.basicAuth = {
          secret = uploadAuth;
          realm = "ncps upload";
          # ncps has no use for the credential, so don't pass it on.
          removeHeader = true;
        };

        resources.ingresses.ncps-upload = {
          metadata.annotations."traefik.ingress.kubernetes.io/router.middlewares" =
            "${namespace}-${uploadAuth}@kubernetescrd";
          spec = {
            ingressClassName = "traefik";
            rules = [
              {
                host = "ncps.${domain}";
                http.paths = [
                  {
                    path = "/upload";
                    pathType = "Prefix";
                    backend.service = {
                      name = "ncps";
                      port.number = 8501;
                    };
                  }
                ];
              }
            ];
            # The chart's Ingress owns the certificate (cert-manager annotation);
            # this one only reuses the secret.
            tls = [
              {
                secretName = "ncps-tls";
                hosts = [ "ncps.${domain}" ];
              }
            ];
          };
        };

        # /metrics is for the in-cluster Prometheus scrape (ServiceMonitor →
        # ClusterIP Service), not for the public: ncps registers it on the same
        # :8501 listener the chart's `/` Ingress routes to, and its GET-token
        # middleware exempts it. Like /upload above, this longer-path Ingress
        # wins over the chart's `/`, and the middleware rewrites the path to
        # one ncps has no route for, so the public gets ncps' own 404. An
        # ipAllowList cannot express "deny all": Traefik v3.8 refuses to build
        # one with an empty sourceRange, and any non-empty range invites
        # X-Forwarded-For games. The ClusterIP scrape never passes Traefik.
        resources.middlewares.ncps-metrics-deny.spec.replacePath.path = "/metrics-not-public";

        resources.ingresses.ncps-metrics = {
          metadata.annotations."traefik.ingress.kubernetes.io/router.middlewares" =
            "${namespace}-ncps-metrics-deny@kubernetescrd";
          spec = {
            ingressClassName = "traefik";
            rules = [
              {
                host = "ncps.${domain}";
                http.paths = [
                  {
                    path = "/metrics";
                    pathType = "Prefix";
                    backend.service = {
                      name = "ncps";
                      port.number = 8501;
                    };
                  }
                ];
              }
            ];
            tls = [
              {
                secretName = "ncps-tls";
                hosts = [ "ncps.${domain}" ];
              }
            ];
          };
        };

        # CNPG backups and WAL archiving for the cluster below. Without this the
        # `barman-cloud.cloudnative-pg.io` plugin has no ObjectStore to write to,
        # WAL is never recycled and the WAL volume fills until Postgres won't start.
        templates.garageObjectStore.${objectStoreName} = {
          inherit namespace;
          awsDefaultRegion = "backup";
          destinationPath = "s3://ncps-backup/backups";
          endpointUrl = "http://garage-backup.garage-operator.svc.cluster.local:3900";
          S3Credentials = {
            accessKeyId = {
              name = "ncps-backup-s3-secret-key";
              key = "MINIO_ACCESS_KEY_ID";
            };
            secretAccessKey = {
              name = "ncps-backup-s3-secret-key";
              key = "MINIO_SECRET_ACCESS_KEY";
            };
          };
        };

        helm.releases.ncps = {
          chart = charts.kalbasit.ncps;

          values = {
            replicaCount = 1;
            mode = "statefulset";

            config = {
              upstream.caches = [
                {
                  url = "https://cache.nixos.org";
                  publicKey = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";
                }

                {
                  url = "https://nix-community.cachix.org";
                  publicKey = "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs=";
                }

                {
                  url = "https://nix-gaming.cachix.org";
                  publicKey = "nix-gaming.cachix.org-1:nbjlureqMbRAxR1gJ/f3hxemL9svXaZF/Ees8vCUUs4=";
                }

                {
                  url = "https://devenv.cachix.org";
                  publicKey = "devenv.cachix.org-1:w1cLUi8dv3hnoSPGAuibQv+f9TZLr6cv/Hm9XgU50cw=";
                }

                # The NixOS CUDA team's cache (formerly cuda-maintainers.cachix.org):
                # CUDA-enabled nixpkgs builds, which cache.nixos.org never has
                # because CUDA is unfree. Key checked 2026-12-01 with
                # `nix store verify --no-contents --store https://cache.nixos-cuda.org`
                # against a real narinfo signature (a wrong key reports "untrusted").
                {
                  url = "https://cache.nixos-cuda.org";
                  publicKey = "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M=";
                }

                # numtide's cache for llm-agents.nix (claude-code, codex, hermes-agent,
                # antigravity-cli, ...): the url and key from that flake's own nixConfig,
                # which clients ignore as untrusted, so without this codex builds from
                # source (Rust, ~30 min) after every llm-agents bump. Key checked
                # 2026-12-03 the same way as the CUDA one, on codex-0.172.0.
                {
                  url = "https://cache.numtide.com";
                  publicKey = "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=";
                }
              ];

              hostname = "ncps.${domain}";
              server.addr = ":8501";
              # Trusted CI slots push their builds here from a post-build-hook
              # (modules/rites/_forgejo-ephemeral-trusted.nix).
              permissions.allowPut = true;

              signing = {
                # Minted by the `ncps-signing-key` clan var (see
                # reliquary/ncps) rather than auto-generated by ncps, so the
                # public key clients trust is stable across a rebuild of this app.
                # The chart requires the data key to be named `signing-key`.
                existingSecret = signingKeySecret;

                # Second line of defence on PUT, behind the basic auth on /upload
                # (the `ncps-upload` Ingress below): an upload is stored only when
                # its narinfo is signed by the runners' CI key (the
                # `nix-ci-signing-key` clan var). Fail-closed: an empty key list
                # rejects every upload.
                #
                # ncps checks this list only on PUT, then keeps the uploader's
                # signature and adds its own (`sign-narinfo`), and clients
                # trust only ncps' key. A CI key rotation therefore needs no
                # overlap here and no client change: only the current key is
                # listed, and paths signed by an older one keep substituting
                # (README "Rotate the CI keys").
                requireTrustedSignature = true;
                trustedUploadKeys = [
                  (lib.removeSuffix "\n" (builtins.readFile (vars.shared "nix-ci-signing-key" "key.pub")))
                ];
              };

              cache.maxSize = "500G";

              storage = {
                type = "s3";
                s3 = {
                  bucket = "ncps";
                  endpoint = "http://garage-s3-api.garage-operator.svc.cluster.local:3900";
                  region = "main";
                  # Garage only serves path-style addressing on the plain service
                  # endpoint; the chart defaults this to false (AWS vhost style).
                  forcePathStyle = true;
                  # Created by resources.garageKeys.ncps in the garage-operator app
                  # and mirrored into this namespace by reflector. Supplies the
                  # access-key-id / secret-access-key keys the chart expects.
                  existingSecret = "ncps-s3-secret-key";
                };
              };

              database = {
                type = "postgresql";
                postgresql = {
                  # `existingSecret` is deliberately left unset. The chart hardcodes
                  # the key it reads out of that secret (`database-url`, see
                  # `ncps.cacheDatabaseURLEnv` in the chart's _helpers.tpl), while
                  # CNPG publishes the connection string under `uri` in
                  # ${db-cluster-name}-app. Neither side can rename its key, so the
                  # URL is injected by overriding CACHE_DATABASE_URL on the workloads
                  # below instead. The settings here only feed the chart-managed
                  # secret that the override makes redundant; they are filled in so
                  # the rendered config still describes the real target.
                  host = "${db-cluster-name}-rw.${namespace}.svc.cluster.local";
                  port = 5432;
                  database = "app";
                  username = "app";
                  sslMode = "require";
                };
              };

              # Distributed locks on ncps-redis (README "ncps on Redis").
              redis = {
                enabled = true;
                # HAProxy routes only to the Redis that is master with a
                # connected replica. Never ncps-redis-master, which keeps
                # pointing at a dead pod while another one is Pending.
                addresses = [ "ncps-redis-haproxy:6379" ];
                # The chart reads key `password` (and an optional `username`)
                # from it, which is what the SopsSecret holds.
                existingSecret = redis.passwordSecret;
              };

              lock = {
                # Implied by redis.enabled; stated so the values say what runs.
                backend = "redis";
                # With one replica, fall back to in-process locks (what ncps
                # used before Redis) while Redis is unreachable, instead of
                # failing every NAR read and upload. It breaks the guarantees
                # once replicaCount > 1: decide again before raising it.
                allowDegradedMode = true;
              };

              observability = {
                # With no collector (grpcURL ""), enabled=true dumps traces,
                # metrics and logs to stdout as pretty-printed JSON at ~1 MB/s;
                # kubelet's 10 MiB x 5 rotation then keeps only ~1 minute of
                # logs, and the HOM-32 incident lost all relevant ncps logs.
                # Disabled, the OTel exporters write to io.Discard; the normal
                # zerolog log lines are a separate pipeline and stay.
                opentelemetry.enabled = false;
                # /metrics on the main :8501 server. Caveat (rc18 upstream
                # bug): SetupOTelSDK installs the discard meter provider
                # before the Prometheus one, and the OTel global delegates
                # init-time meters only to the FIRST provider — so every
                # ncps_* counter (created in package init() in pkg/cache,
                # pkg/lock, pkg/ncps) stays on the discard exporter and never
                # reaches /metrics. Only the otelchi HTTP metrics, created
                # later in server.New, appear. The counters return once
                # upstream fixes the provider order; the ServiceMonitor below
                # is kept for them.
                prometheus.enabled = true;
              };
            };

            # v0.9.4 shipped these hardened defaults in the chart; v0.10.0-rcX
            # moved them to opt-in ({}). Restore them explicitly so the upgrade
            # doesn't silently drop the security posture.
            podSecurityContext = {
              seccompProfile.type = "RuntimeDefault";
              runAsNonRoot = true;
              runAsUser = 1000;
              runAsGroup = 1000;
              fsGroup = 1000;
              fsGroupChangePolicy = "OnRootMismatch";
            };

            securityContext = {
              allowPrivilegeEscalation = false;
              capabilities.drop = [ "ALL" ];
              readOnlyRootFilesystem = true;
            };

            # Without requests ncps-0 was BestEffort (cgroup weight 1) and lost
            # the CPU first when CI slots on its node pulled closures through
            # it (HOM-32, 2026-11-30). 14-day usage: CPU p99 0.08, max 0.4;
            # memory max 298Mi. The CPU request is for weight under contention
            # during a CI burst, not for p95. No CPU limit: throttling would
            # starve it on purpose.
            #
            # Memory: 1Gi was too little under a CI burst. On 2026-12-05 12:12
            # five cold slots pulled closures at once and ncps hit the limit
            # (anon RSS ~740Mi plus page cache) and was OOM-killed; every running
            # download got a 502. 2Gi, not more: ncps runs on sol, whose pods have
            # ~2 GiB of headroom under kubelet's line since #203. The 512Mi
            # request reserves part of the burst for scheduling.
            resources = {
              requests = {
                cpu = "250m";
                memory = "512Mi";
              };
              limits.memory = "2Gi";
            };

            # The chart would set GOMEMLIMIT to the whole memory limit, leaving
            # no headroom for non-heap memory and the page cache charged to the
            # pod. The big non-heap term is kernel TCP socket memory, charged to
            # the memcg and invisible to Go: 282 MiB at the 2026-12-05 burst
            # (heap 739 MiB + sockets killed the 1Gi pod), and it grows with the
            # number of concurrent streams. Hence ~60% of the limit, with the
            # CI slots capping their connections (forgejo-runner-ephemeral.nix,
            # http-connections). Setting it here replaces the chart's own (it skips it when
            # extraEnvVars has one). The fsck CronJob gets it too, which does
            # no harm: it peaks at ~96Mi and has no limit.
            extraEnvVars = [
              {
                name = "GOMEMLIMIT";
                value = "1200MiB";
              }
            ];

            # Nightly integrity check + repair. The v0.10.0-rc series added fsck
            # repairs for narinfo↔NAR compression drift and chunked-NAR residue;
            # running it periodically keeps the cache self-healing.
            fsck = {
              enabled = true;
              schedule = "0 3 * * *"; # 3 AM nightly (2 AM is the CNPG backup)
              repair = true;
            };

            # `service` and `ingress` are top-level chart values, NOT part of
            # `config` — nesting them under it renders no Ingress at all.
            service = {
              type = "ClusterIP";
              port = 8501;
              portName = "http";
              annotations = { };
            };

            # The chart's ServiceMonitor scrapes /metrics on the `http` port
            # above (the Service already exposes it). The release label is the
            # observability Prometheus' serviceMonitorSelector, as for the
            # other monitors. Top-level chart value, NOT under `config`.
            # Today it carries the otelchi HTTP metrics; the ncps_* counters
            # join once upstream fixes the meter-provider order (see above).
            serviceMonitor = {
              enabled = true;
              labels.release = "kube-prometheus-stack";
            };

            ingress = {
              enabled = true;
              className = "traefik";
              annotations = ingressAnnotations {
                glance = {
                  name = "Ncps";
                  icon = "di:nixos";
                  url = "https://ncps.${domain}";
                  description = "Nix Binary Cache";
                  id = "ncps";
                  parent = "ncps";
                  category = "platform";
                };
              };

              hosts = [
                {
                  host = "ncps.${domain}";
                  paths = [
                    {
                      path = "/";
                      pathType = "Prefix";
                    }
                  ];
                }
              ];

              tls = [
                {
                  secretName = "ncps-tls";
                  hosts = [ "ncps.${domain}" ];
                }
              ];
            };
          };
        };

        # The chart only ever reads the connection string from CACHE_DATABASE_URL,
        # so pointing that env at CNPG's generated secret is enough — no chart
        # `existingSecret` is involved. `migration.mode` defaults to
        # "initContainer", so the init container needs the same value. Every other
        # pod the chart renders needs it too: the fsck CronJob went without it and
        # failed every night on `password authentication failed for user "app"`,
        # because the chart's own `ncps` secret holds stale credentials. Any
        # migrate-*-job hook enabled later needs the same override.
        resources.statefulSets.ncps.spec.template.spec = {
          containers.ncps.env.CACHE_DATABASE_URL = databaseURL;
          # The migration init container reads DATABASE_URL on v0.9.4; upstream has
          # since renamed it to CACHE_DATABASE_URL to match the
          # --cache-database-url flag. Set both so this survives the chart bump —
          # whichever one the image ignores is just an unused env var.
          initContainers.migration.env = {
            DATABASE_URL = databaseURL;
            CACHE_DATABASE_URL = databaseURL;
          };
        };

        resources.cronJobs.ncps-fsck.spec.jobTemplate.spec.template.spec.containers.fsck.env.CACHE_DATABASE_URL =
          databaseURL;

        templates.cnpg-database-cluster.${db-cluster-instance} = {
          inherit namespace;
          overrideObjectStore = objectStoreName;

          cluster = {
            annotations = {
              "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
              "argocd.argoproj.io/sync-hook" = "PreSync";
            };

            spec = {
              imageName = "ghcr.io/cloudnative-pg/postgresql:18.1-minimal-trixie";
              storage.size = "10Gi";
              walStorage.size = "10Gi";
              plugins = [
                {
                  isWALArchiver = true;
                  parameters.barmanObjectName = objectStoreName;
                }
              ];

              # Its own parameters: the template default dropped to 128MB on
              # 2026-12-01, and the database (482 MB) is the one cluster that
              # needs more. 512MB (was 1GB) still holds all of it; live postgres
              # memory per instance was 278-368 Mi. Setting this replaces the
              # template's whole set.
              postgresql.parameters = {
                shared_buffers = "512MB";
                max_connections = "200";
                log_statement = "ddl";
              };

              # On 2026-11-30 (HOM-32) CI slots saturated luna, and the BestEffort
              # primary's instance manager stopped answering kubelet probes. Liveness
              # failed after 30 s (3 x 10 s) and kubelet killed it at 10:31:26. CNPG
              # began a failover at 10:31:34, but the old primary sat in a 180 s
              # smart shutdown, refusing new connections, so -1 was promoted only at
              # 10:35:27. ncps had no database (503) for ~4 min.
              #
              # - requests make the pods Burstable with a real CPU weight. 14-day
              #   usage per instance: CPU p99 0.05, max 0.37; memory max 507Mi.
              #   No CPU limit. CNPG's webhook rejects a memory request below
              #   shared_buffers (512MB since 2026-12-01; it was 1GB with a 1280Mi
              #   request), so the request is 640Mi. The memory limit leaves room
              #   above it because an OOM kill of the primary is a failover.
              # - liveness ~60 s (6 x 10 s, 10 s timeout) so a starved instance is
              #   not killed. CNPG applies probes.liveness before deriving the
              #   threshold from livenessProbeTimeout (pkg/specs/pods.go, v1.30.2).
              # - smartShutdownTimeout 10 s: on SIGTERM (liveness kill, drain, pod
              #   delete) the smart phase waits for clients to disconnect, and ncps'
              #   pooled connections never do, so it always ran the full 180 s.
              #   After 10 s the instance manager goes to a fast shutdown.
              # - failoverDelay 30 s so a short gap in the operator's status calls
              #   is not a failover.
              # - primaryUpdateMethod switchover: a rolling update promotes an
              #   up-to-date replica, and the old primary gets a CHECKPOINT and a
              #   fast shutdown at once (no smart phase). switchoverDelay (3600) only
              #   bounds that fast shutdown, which waits for WAL archiving, so it
              #   matters only when archiving to garage-backup is broken.
              #
              # Real primary loss now: a dead node is replaced after failoverDelay
              # (30 s) plus promotion. A wedged primary is killed after ~60 s, takes
              # up to 10 s more to shut down, then is replaced.
              resources = {
                requests = {
                  cpu = "100m";
                  memory = "640Mi";
                };
                limits.memory = "2Gi";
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

          # Ncps uses the default database created with the cluster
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

      # Named `ncps-backup` for the same reason as `forgejo-backup` below:
      # garage-main already owns an `ncps` bucket/key pair (the binary cache's
      # own NAR storage) in this namespace. This one only holds CNPG backups and
      # WAL for pg-ncps-rev1.
      garage.keys.ncps-backup = {
        cluster = "backup";
        secret.namespace = "ncps";
      };

      # The key names are left at the operator's defaults (access-key-id /
      # secret-access-key) on purpose: those are exactly the two keys the
      # ncps chart reads when config.storage.s3.existingSecret is set.
      garage.keys.ncps = {
        cluster = "main";
        secret = {
          namespace = "ncps";
          accessKeyIdKey = null;
          secretAccessKeyKey = null;
        };
      };
    };

  perSystem =
    {
      pkgs,
      system,
      ...
    }:
    let
      # nixhelm pins the ncps chart at v0.9.4, which predates the fix for
      # opaque upstream NAR URLs (kalbasit/ncps#1331, first in v0.10.0-rc10).
      # Cachix upstreams serve `nar/<uuid>.nar.zst` paths that v0.9.4 rejects
      # with HTTP 500 "invalid nar hash", which nix treats as a hard error
      # and refuses to fall through to the next substituter. Pull the fixed
      # chart directly until nixhelm catches up (or v0.10.0 goes stable).
      ncps-chart = pkgs.stdenv.mkDerivation {
        name = "helm-chart-ghcr.io-kalbasit-helm-ncps-v0.10.0-rc18";
        nativeBuildInputs = [ pkgs.cacert ];

        phases = [ "installPhase" ];
        installPhase = ''
          export HELM_CACHE_HOME="$TMP/.nix-helm-build-cache"
          out_dir="$TMP/temp-chart-output"
          mkdir -p "$out_dir"

          ${pkgs.kubernetes-helm}/bin/helm pull \
            --version v0.10.0-rc18 \
            oci://ghcr.io/kalbasit/helm/ncps \
            -d "$out_dir" \
            --untar

          mv "$out_dir/ncps" "$out"
        '';

        outputHashMode = "recursive";
        outputHashAlgo = "sha256";
        outputHash = "sha256-UrRli9J8vorLAahyvctzxue06nHEklZYUH5p8/cqFo0=";
      };
    in
    {
      # Replaces nixhelm's kalbasit entry, so the application gets the fixed chart.
      nixidy.charts."kalbasit/ncps" = ncps-chart;
      # CRD options from the same chart the application deploys.
      nixidy.crds.definitions.ncps.chart = ncps-chart;
    };
}
