# OT-CONTAINER-KIT redis-operator: real Redis with AOF and Sentinel, for the
# applications that need a Redis (HOM-45). It runs no Redis itself; each
# application declares its own RedisReplication (the first is ncps-redis in the
# ncps app) and the operator builds the StatefulSets, Services and Sentinels.
#
# The CRDs (Redis, RedisCluster, RedisReplication, RedisSentinel) ship with the
# chart and are installed by this application, so it has to be synced before any
# application that declares one of those resources.
{ self, ... }:
{
  nixidy.envs.prod.apps.redis-operator =
    { charts, ... }:
    let
      namespace = "redis-operator";
    in
    {
      applications.redis-operator = {
        inherit namespace;
        createNamespace = true;
        # The four CRDs total 1.6 MB, each over the 256 KiB limit of the
        # last-applied-configuration annotation that client-side apply writes.
        # Server-side apply keeps no such annotation. Same as cloudnative-pg and
        # garage-operator.
        syncPolicy.syncOptions.serverSideApply = true;

        helm.releases.redis-operator = {
          chart = charts.ot-container-kit.redis-operator;

          values = {
            # HOM-77 PR 3a: platform (Never); chart 0.28.1 top-level value
            # reaches the operator Deployment. No Redis CRs run today.
            priorityClassName = "platform";
            redisOperator = {
              # The chart defaults to its appVersion; pinned so a chart bump is the
              # only thing that moves the image.
              imageTag = "v0.27.0";
              initContainerImageTag = "v0.27.0";
              # The chart's `Always` would ask quay.io on every restart. quay.io
              # is not behind the Harbor mirror (modules/stc/_taghmata.nix mirrors
              # docker.io only), so containerd pulls it directly.
              imagePullPolicy = "IfNotPresent";

              # Admission webhook only validates masterSlaveAntiAffinity; nothing
              # here uses it, and off means no cert-manager Certificate to keep.
              webhook = false;

              # Plain HTTP on :8080; VMAgent discovers the pod's metrics port.
              metrics.enabled = true;
            };

            # Leader election is on, but the operator sits on no data path: Redis
            # and Sentinel keep serving and failing over while it is down; only
            # reconciles (and the -master Service relabel) wait for it.
            replicas = 1;

            # The chart's default is 500m/500Mi guaranteed. One controller
            # reconciling a few CRs every 30 s needs a fraction of that.
            resources = {
              requests = {
                cpu = "20m";
                memory = "96Mi";
              };
              limits = {
                memory = "256Mi";
                # Helm merges values into the chart's defaults; null removes its
                # 500m CPU limit rather than keeping it beside these.
                cpu = null;
              };
            };

            # The image is distroless/static:nonroot (USER 65532).
            podSecurityContext = {
              runAsNonRoot = true;
              runAsUser = 65532;
              runAsGroup = 65532;
              seccompProfile.type = "RuntimeDefault";
            };
            securityContext = {
              allowPrivilegeEscalation = false;
              readOnlyRootFilesystem = true;
              capabilities.drop = [ "ALL" ];
            };
          };
        };
      };
    };

  perSystem =
    { system, ... }:
    {
      nixidy.crds.definitions.redis-operator.chart =
        self.inputs.nixhelm.chartsDerivations.${system}.ot-container-kit.redis-operator;
    };
}
