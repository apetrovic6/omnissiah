{ self, ... }: {
  nixidy.envs.prod.apps.garage-operator =
    {
      charts,
      config,
      lib,
      vars,
      ...
    }:
    let
      namespace = "garage-operator";
      domain = config.noosphere.domain;

      cluster-main = import ./_cluster-main {
        inherit
          config
          lib
          namespace
          domain
          vars
          ;
        inherit (self.lib) sccacheCiKey;
      };
      cluster-backup = import ./_cluster-backup { inherit config namespace domain; };
    in
    {
      imports = [
        ../../../_modules/templates/garage-admin-metrics.nix
        cluster-main
        cluster-backup
        ./_block-census.nix
        # The web admin UI Garage serves from v2.6.0 on, one host per cluster.
        (import ./_admin-ui-ingress.nix {
          cluster = "main";
          inherit namespace domain;
        })
        (import ./_admin-ui-ingress.nix {
          cluster = "backup";
          inherit namespace domain;
        })
      ];
      applications.garage-operator = {
        inherit namespace;
        createNamespace = true;
        # The garageclusters CRD is ~1.1 MB. Client-side apply stores the whole
        # manifest in the last-applied-configuration annotation, capped at 256 KiB,
        # so every sync failed on that one resource and a CRD change in an operator
        # upgrade would never apply. Server-side apply keeps no such annotation.
        syncPolicy.syncOptions.serverSideApply = true;

        sopsSecrets = [
          "garage-main-rpc-secret"
          "garage-main-admin-token"
          "garage-backup-rpc-secret"
          "garage-backup-admin-token"
          "kaneo-s3-key"
          "memos-s3-key"
          "sccache-garage-key"
        ];

        helm.releases.garage-operator = {
          chart = charts.rajsinghtech.garage-operator;
          values = {
            # One pod. The operator is leader-elected (chart default
            # leaderElection.enabled), so the other two only waited for the
            # lease: ~180Mi live and 384Mi/30m requested between them.
            # A pod restart is back in under 30 s. If the pod's node dies, it
            # is rescheduled only after the default 300 s toleration, so about
            # 5 min. Meanwhile the webhooks (failurePolicy Fail) reject every
            # Garage CR write, and a storage rollout in flight has nobody
            # driving it: never reboot the operator's node during a Garage
            # rollout. ArgoCD retries the rejected writes.
            replicaCount = 1;

            # The chart can render a Grafana dashboard ConfigMap
            # (`<release>-garage-dashboard`, key `garage-prometheus.json`, with bucket size
            # and object-quota panels). Grafana picks it up through the dashboard sidecar
            # that kube-prometheus-stack runs by default
            # (grafana.sidecar.dashboards.enabled = true, label `grafana_dashboard`, value
            # "1", searchNamespace ALL), so the label below is not decoration: without it
            # the ConfigMap exists and nothing loads it. One ConfigMap for the release, so
            # both clusters show up in the same dashboard rather than two of the same name.
            grafanaDashboard = {
              enabled = true;
              labels.grafana_dashboard = "1";
            };

            # The operator's own /metrics (HTTPS :8443, authn/authz through
            # TokenReview + SubjectAccessReview) is the only source of per-bucket
            # quota series (garage_operator_bucket_*): Garage's admin /metrics,
            # scraped by the two garageAdminMetrics ServiceMonitors, has no
            # per-bucket numbers at all. The sccache bucket's quota alert
            # (prometheus-stack/garage-alerts.nix, group garage.bucket) reads the
            # utilization ratio from here, so this monitor is load-bearing. The
            # release label is the observability Prometheus' serviceMonitorSelector.
            serviceMonitor = {
              enabled = true;
              labels.release = "kube-prometheus-stack";
            };

            # Deliberately left off. The chart's bundled rule set covers the same ground as
            # resources.prometheusRules.garage in apps/augur/prometheus-stack/garage-alerts.nix
            # -- and three of its names (GarageClusterUnhealthy, GarageClusterUnavailable,
            # GarageBlockResyncErrors) are identical to rules written here, with different
            # expressions. Enabling both would emit two different alerts with the same name
            # on the same topic. Verified on 2026-11-06: `kubectl get prometheusrule -A`
            # shows no garage-operator rules, so nothing is colliding today.
          };
        };

        # The chart creates the `garage-operator-metrics-reader` ClusterRole
        # (get on the /metrics non-resource URL) but binds it to nobody -- the
        # kubebuilder scaffold leaves that to the installation. Without this
        # binding the operator's SubjectAccessReview rejects Prometheus' token and
        # the ServiceMonitor above scrapes 401s. Subject: the Prometheus CR's own
        # ServiceAccount (observability/prometheus-prometheus).
        resources.clusterRoleBindings.garage-operator-metrics-reader-prometheus = {
          roleRef = {
            apiGroup = "rbac.authorization.k8s.io";
            kind = "ClusterRole";
            name = "garage-operator-metrics-reader";
          };
          subjects = [
            {
              kind = "ServiceAccount";
              name = "prometheus-prometheus";
              namespace = "observability";
            }
          ];
        };
      };
    };

  perSystem = { pkgs, ... }: {
    nixidy.charts."rajsinghtech/garage-operator" =
      "${self.inputs.garage-operator}/charts/garage-operator";
    nixidy.crds.definitions.garage-operator.chart = pkgs.runCommand "garage-operator-chart" { } ''
      cp -r ${self.inputs.garage-operator}/charts/garage-operator $out
    '';
  };
}
