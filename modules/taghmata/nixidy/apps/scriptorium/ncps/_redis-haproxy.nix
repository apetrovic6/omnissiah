# ncps-redis-haproxy: the address clients use for ncps-redis
# (ncps-redis-haproxy.ncps:6379), routing to whichever Redis currently is the
# master by asking each one (see ./_haproxy-cfg.nix for the check).
#
# Why not the operator's ncps-redis-master Service: the operator relabels the
# master only in reconcileStatus, and reconcileRedis returns before that while
# either StatefulSet is not fully Ready ("waiting for redis statefulset to be
# ready", internal/controller/redisreplication/redisreplication_controller.go in
# v0.27.0). With required anti-affinity and a node down, one Redis pod stays
# Pending, so after Sentinel's failover the -master Service would keep pointing
# at the dead pod. HAProxy follows the promotion on its own.
#
# The image is docker.io (chart default repository), so containerd pulls it
# through the Harbor docker.io mirror (stc/taghmata.nix).
{
  namespace,
  redisName,
  clusterSize,
  passwordSecret,
}:
{ charts, lib, ... }:
let
  name = "${redisName}-haproxy";
  # The chart's selector labels (haproxy.selectorLabels): the release name
  # contains "haproxy", so the fullname is the release name itself.
  selectorLabels = {
    "app.kubernetes.io/name" = "haproxy";
    "app.kubernetes.io/instance" = name;
  };

  # The operator names the pods <redisName>-<ordinal> under the headless Service
  # <redisName>-headless (the StatefulSet's serviceName).
  servers = map (i: {
    name = "${redisName}-${toString i}";
    address = "${redisName}-${toString i}.${redisName}-headless.${namespace}.svc.cluster.local:6379";
  }) (lib.range 0 (clusterSize - 1));
in
{
  applications.ncps.helm.releases.${name} = {
    chart = charts.haproxytech.haproxy;
    # The chart renders its ServiceMonitor only when the API server advertises
    # monitoring.coreos.com/v1; `helm template` has no API server to ask.
    extraOpts = [
      "--api-versions"
      "monitoring.coreos.com/v1"
    ];

    values = {
      image.tag = "3.4.9";
      replicaCount = 2;

      # Ports of the container and, by the chart's service.yaml, of the Service.
      # null drops the chart's default http/https/stat entries that Helm would
      # otherwise merge in.
      containerPorts = {
        redis = 6379;
        prometheus = 8404;
        http = null;
        https = null;
        stat = null;
      };

      # The password reaches haproxy.cfg only as ${REDIS_PASSWORD}.
      extraEnvs = [
        {
          name = "REDIS_PASSWORD";
          valueFrom.secretKeyRef = {
            name = passwordSecret;
            key = "password";
          };
        }
      ];

      config = import ./_haproxy-cfg.nix { inherit servers; };

      # Not tied to backend health on purpose: with no master, both pods going
      # unready together gains nothing.
      #
      # Timeouts above the 1 s default: on 2026-11-30 (HOM-32) a CPU-saturated
      # node failed the liveness probe and restarted a healthy HAProxy, cutting
      # every pooled connection through it. Liveness now needs ~60 s of failures.
      readinessProbe = {
        httpGet = {
          path = "/healthz";
          port = "prometheus";
        };
        timeoutSeconds = 3;
      };
      livenessProbe = {
        httpGet = {
          path = "/healthz";
          port = "prometheus";
        };
        timeoutSeconds = 3;
        failureThreshold = 6;
      };

      PodDisruptionBudget = {
        enable = true;
        maxUnavailable = 1;
      };

      affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution = [
        {
          weight = 100;
          podAffinityTerm = {
            labelSelector.matchLabels = selectorLabels;
            topologyKey = "kubernetes.io/hostname";
          };
        }
      ];

      # The chart runs `-f /usr/local/etc/haproxy/haproxy.cfg`; the image's
      # entrypoint makes that `haproxy -W -db -f …` (master-worker, foreground,
      # no pid file). haproxy.cfg has no stats socket and no chroot, so nothing
      # writes to the root fs. Proven with this image, read-only, uid 1000 and no
      # capabilities in a NixOS VM test (HOM-45, .agent-brief/progress.md).
      # uid 1000 is the image's own `haproxy` user; every port is above 1024.
      podSecurityContext = {
        runAsNonRoot = true;
        runAsUser = 1000;
        runAsGroup = 1000;
        seccompProfile.type = "RuntimeDefault";
      };
      securityContext = {
        # The chart renders the container securityContext only with this set.
        enabled = true;
        allowPrivilegeEscalation = false;
        readOnlyRootFilesystem = true;
        capabilities.drop = [ "ALL" ];
      };

      resources = {
        requests = {
          cpu = "10m";
          memory = "32Mi";
        };
        limits.memory = "64Mi";
      };

      # HAProxy needs no Kubernetes API, and the Role only exists for PSPs.
      serviceAccount.automountServiceAccountToken = false;
      rbac.create = false;

      # HAProxy's built-in exporter on :8404/metrics. The observability
      # Prometheus selects monitors by {release: kube-prometheus-stack}.
      serviceMonitor = {
        enabled = true;
        extraLabels.release = "kube-prometheus-stack";
      };
    };
  };
}
