# OT-CONTAINER-KIT redis-operator: real Redis with AOF and Sentinel, for the
# applications that need a Redis (HOM-45). It runs no Redis itself; each
# application declares its own RedisReplication (the first is ncps-redis in the
# ncps app) and the operator builds the StatefulSets, Services and Sentinels.
#
# The CRDs (Redis, RedisCluster, RedisReplication, RedisSentinel) ship with the
# chart and are installed by this application, so it has to be synced before any
# application that declares one of those resources.
{ ... }:
{
  nixidy.envs.prod.apps.redis-operator =
    { charts, ... }:
    let
      namespace = "redis-operator";
      # The chart's selector label for the operator pod (redisOperator.selectorLabels).
      selectorLabels.name = "redis-operator";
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
            redisOperator = {
              # The chart defaults to its appVersion; pinned so a chart bump is the
              # only thing that moves the image.
              imageTag = "v0.27.0";
              initContainerImageTag = "v0.27.0";
              # The chart's `Always` would ask quay.io on every restart. quay.io
              # is not behind the Harbor mirror (stc/taghmata.nix mirrors
              # docker.io only), so containerd pulls it directly.
              imagePullPolicy = "IfNotPresent";

              # Admission webhook only validates masterSlaveAntiAffinity; nothing
              # here uses it, and off means no cert-manager Certificate to keep.
              webhook = false;

              # Plain HTTP on :8080 (the operator's --metrics-secure defaults to
              # false), scraped by the PodMonitor below.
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
                cpu = "50m";
                memory = "128Mi";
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

        # The chart renders no metrics Service and no ServiceMonitor, so a
        # PodMonitor on the container's `metrics` port. The observability
        # Prometheus selects monitors by {release: kube-prometheus-stack}.
        resources.podMonitors.redis-operator = {
          metadata = {
            inherit namespace;
            labels.release = "kube-prometheus-stack";
          };
          spec = {
            selector.matchLabels = selectorLabels;
            namespaceSelector.matchNames = [ namespace ];
            podMetricsEndpoints = [ { port = "metrics"; } ];
          };
        };
      };
    };

  perSystem =
    { pkgs, ... }:
    let
      # nixhelm has no ot-container-kit/redis-operator yet (a PR to
      # nix-community/nixhelm is open). Switch to the nixhelm chart, and delete
      # this, once it is upstream: the hash below is the same chartHash nixhelm
      # records for 0.27.0, so the rendered output will not change.
      redis-operator-chart = pkgs.fetchzip {
        url = "https://github.com/OT-CONTAINER-KIT/helm-charts/releases/download/redis-operator-0.27.0/redis-operator-0.27.0.tgz";
        hash = "sha256-ngNmB9+jZ/ABlgbMRA7P5EU/sw+fA1gbLFgXQZSZLb0=";
      };
    in
    {
      nixidy.charts."ot-container-kit/redis-operator" = redis-operator-chart;
      nixidy.crds.definitions.redis-operator.chart = redis-operator-chart;
    };
}
