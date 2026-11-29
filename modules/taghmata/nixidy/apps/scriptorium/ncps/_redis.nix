# ncps-redis: a three-node Redis with Sentinel failover, for ncps' distributed
# locks (HOM-45). Not wired to ncps yet: config.redis.enabled stays false in
# ./default.nix until it is.
#
# From this one resource the redis-operator (apps/enginarium/redis-operator)
# builds, at runtime:
#   StatefulSet ncps-redis        the three Redis pods, one per node
#   StatefulSet ncps-redis-s      the three Sentinels (service ncps-redis-s-hl:26379,
#                                 master name `mymaster`)
#   Service ncps-redis-master     follows the current master: the operator
#                                 relabels redis-role=master on each reconcile
#                                 (every 30 s), so clients use plain
#                                 redis://ncps-redis-master.ncps:6379 and need no
#                                 Sentinel support (ncps has none)
#   Service ncps-redis-replica, ncps-redis, -headless, -additional, -metrics
#   PodDisruptionBudget for the Redis pods
# After a failover the -master Service can lag Sentinel by up to one reconcile
# period; see the failover tests in the README.
#
# A restarted Sentinel boots with the image defaults, not the values below:
# entrypoint-sentinel.sh writes `sentinel monitor mymaster 0.0.0.0`,
# down-after 30000 and failover-timeout 180000, and only the operator's next
# full reconcile (configureSentinelPod: SENTINEL MONITOR + SET) points it at the
# real master with these timings. Until then that Sentinel cannot vote usefully.
#
# Images are quay.io, which is not behind the Harbor mirror (stc/taghmata.nix
# mirrors docker.io only), so containerd pulls them directly.
{ namespace }:
let
  name = "ncps-redis";
  passwordSecret = "ncps-redis-password";
  redisConfig = "ncps-redis-config";
  redisVersion = "v8.10.1";
  redisMemoryLimit = "256Mi";

  # Every image runs as USER 1000 (OT-CONTAINER-KIT/redis Dockerfiles), except
  # the exporter, which is FROM scratch and gets the same.
  podSecurityContext = {
    runAsNonRoot = true;
    runAsUser = 1000;
    runAsGroup = 1000;
    fsGroup = 1000;
    fsGroupChangePolicy = "OnRootMismatch";
    seccompProfile.type = "RuntimeDefault";
  };
  # No readOnlyRootFilesystem for Redis and Sentinel: their entrypoints write
  # /etc/redis/redis.conf and sentinel.conf at start.
  securityContext = {
    allowPrivilegeEscalation = false;
    capabilities.drop = [ "ALL" ];
  };

  # One pod per node. Three schedulable nodes (luna, terra, sol; mars is a
  # tainted control plane), so a fourth replica would stay Pending.
  onePerNode = appLabel: {
    podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
      {
        labelSelector.matchLabels.app = appLabel;
        topologyKey = "kubernetes.io/hostname";
      }
    ];
  };
in
{
  applications.ncps = {
    sopsSecrets = [ passwordSecret ];

    # Included at boot by the image's entrypoint.sh (it mounts as
    # /etc/redis/external.conf.d/redis-additional.conf, see
    # spec.redisConfig.additionalRedisConfig below).
    #
    # maxmemory, set here rather than with redisConfig.maxMemoryPercentOfLimit:
    # in v0.27.0 that field only sets REDIS_MAX_MEMORY, which the operator's
    # init-container config generator reads (alpha gate
    # GenerateConfigInInitContainer, off by default) and the image's
    # entrypoint.sh does not, so on its own it would do nothing.
    #
    # 179mb is ~70% of the 256Mi container limit: the rest is headroom for the
    # copy-on-write pages of the forks AOF rewrites and RDB saves make, and for
    # replication buffers. noeviction (Redis' default, written out) because these
    # are locks: a full Redis must refuse writes, not silently drop a held lock.
    resources.configMaps.${redisConfig} = {
      metadata = { inherit namespace; };
      data."redis-additional.conf" = ''
        maxmemory 179mb
        maxmemory-policy noeviction
      '';
    };

    resources.redisReplications.${name} = {
      metadata = {
        inherit namespace;
        annotations = {
          # The CRD comes from the redis-operator application. This only skips
          # the dry run: if ncps syncs before the CRD exists, the apply of this
          # resource still fails (no matches for kind), and syncPolicy.retry on
          # the ncps application (./default.nix) retries it until it does.
          "argocd.argoproj.io/sync-options" = "SkipDryRunOnMissingResource=true";
        };
      };

      spec = {
        # A master and two replicas.
        clusterSize = 3;

        kubernetesConfig = {
          image = "quay.io/opstree/redis:${redisVersion}";
          imagePullPolicy = "IfNotPresent";
          redisSecret = {
            name = passwordSecret;
            key = "password";
          };
          resources = {
            requests = {
              cpu = "25m";
              memory = "64Mi";
            };
            limits.memory = redisMemoryLimit;
          };
        };

        # maxmemory and its policy; see the ConfigMap above.
        redisConfig.additionalRedisConfig = redisConfig;

        # Persistence, explicitly: with a `storage` block the operator sets
        # PERSISTENCE_ENABLED=true on the Redis container
        # (internal/k8sutils/statefulset.go in v0.27.0), and the image's
        # entrypoint.sh then appends `appendonly yes` (AOF, appendfsync left at
        # Redis' everysec) plus RDB snapshots (save 900 1 / 300 10 / 60 10000),
        # all under /data. ncps only keeps short-lived locks here, which would
        # survive losing that data anyway, so this is the default rather than a
        # requirement. Forgejo's instance will depend on it (its queues live in
        # Redis): keep the storage block there, and set appendfsync in
        # redisConfig.additionalRedisConfig if everysec is not enough.
        storage = {
          volumeClaimTemplate.spec = {
            storageClassName = "longhorn";
            accessModes = [ "ReadWriteOnce" ];
            resources.requests.storage = "1Gi";
          };
          # Without this the operator's finalizer deletes every PVC of the
          # replication when the RedisReplication is deleted
          # (internal/k8sutils/finalizer.go:63 in v0.27.0), so a rename, an
          # accidental prune or an ArgoCD app removal would take the data with it.
          # Harmless for ncps' locks; this file is the template for Forgejo's
          # instance, whose queues must survive exactly that. Leftover PVCs
          # (data-ncps-redis-N) are removed by hand.
          keepAfterDelete = true;
        };

        inherit podSecurityContext securityContext;
        affinity = onePerNode name;

        # Node drains go one Redis at a time.
        pdb = {
          enabled = true;
          maxUnavailable = 1;
        };

        # Serves :9121 (port name redis-exporter) in each Redis pod, scraped by
        # the PodMonitor below.
        redisExporter = {
          enabled = true;
          image = "quay.io/opstree/redis-exporter:v1.89.0";
          imagePullPolicy = "IfNotPresent";
          resources = {
            requests = {
              cpu = "10m";
              memory = "32Mi";
            };
            limits.memory = "64Mi";
          };
          securityContext = securityContext // {
            readOnlyRootFilesystem = true;
          };
        };

        sentinel = {
          # Quorum is size/2+1 = 2, set by the operator.
          size = 3;
          image = "quay.io/opstree/redis-sentinel:${redisVersion}";
          imagePullPolicy = "IfNotPresent";
          # Sentinels track the Redis pods by their stable DNS names rather than
          # pod IPs, which change on every restart.
          resolveHostnames = "yes";
          announceHostnames = "yes";
          # The CRD's defaults, written out because they set the failover gap.
          downAfterMilliseconds = "5000";
          failoverTimeout = "10000";
          parallelSyncs = "1";
          # requirepass on the Sentinel port, from the same secret as Redis. It
          # has to be the same password: the Redis pods' preStop hook runs
          # `redis-cli SENTINEL FAILOVER` against the Sentinels with REDISCLI_AUTH,
          # which is the Redis password, and the operator authenticates to
          # Sentinel with this secret.
          redisSecret = {
            name = passwordSecret;
            key = "password";
          };
          resources = {
            requests = {
              cpu = "10m";
              memory = "32Mi";
            };
            limits.memory = "64Mi";
          };
          inherit podSecurityContext securityContext;
          # Upstream's example keeps Sentinels off the Redis nodes. With three
          # schedulable nodes that cannot be placed, so instead one Redis and one
          # Sentinel per node: losing a node takes one of each, and the other two
          # Sentinels are still a quorum.
          affinity = onePerNode "${name}-s";
        };
      };
    };

    # The observability Prometheus selects monitors by
    # {release: kube-prometheus-stack}. The operator labels every Redis pod of
    # this replication app=<name>, role=replication.
    resources.podMonitors.${name} = {
      metadata = {
        inherit namespace;
        labels.release = "kube-prometheus-stack";
      };
      spec = {
        selector.matchLabels = {
          app = name;
          role = "replication";
        };
        namespaceSelector.matchNames = [ namespace ];
        podMetricsEndpoints = [ { port = "redis-exporter"; } ];
      };
    };
  };
}
