{ self, ... }: {
  nixidy.envs.prod.apps.cloudnative-pg =
    {
      charts,
      pkgs,
      ...
    }:
    {
      applications.barman-cloud = {
        namespace = "cnpg-system";

        helm.releases.barman-cloud = {
          chart = charts.cloudnative-pg.plugin-barman-cloud;
        };
      };

      applications.cloudnativepg =
        let
          namespace = "cnpg-system";
        in
        {
          inherit namespace;
          createNamespace = true;
          # Two CNPG CRDs and the cnpg-grafana-dashboard ConfigMap are over the
          # 256 KiB last-applied-configuration limit of client-side apply, so every
          # sync failed on them (since 2026-10-07). Server-side apply keeps no such
          # annotation. Same fix as the garage-operator app.
          syncPolicy.syncOptions.serverSideApply = true;

          helm.releases.cloudnative-pg = {
            chart = charts.cloudnative-pg.cloudnative-pg;

            values = {
              # One operator per worker (luna, terra, sol; mars is a tainted
              # control plane and takes none). Every Postgres failover needs a
              # running operator: the leader decides it. With one replica on
              # each worker, losing any node leaves two, one of which takes
              # the lease at once. On 2026-12-01 two of the three pods sat on
              # luna, so the hostname anti-affinity is required, not
              # preferred. HA decision 2026-12-02.
              #
              # Three replicas on three schedulable nodes leave no free node
              # for a surge pod, so a rolling update replaces one pod at a
              # time instead (maxSurge 0, maxUnavailable 1): two operators
              # stay up throughout. With a worker down the third pod stays
              # Pending until it is back; the other two keep working.
              replicaCount = 3;
              updateStrategy = {
                type = "RollingUpdate";
                rollingUpdate = {
                  maxSurge = 0;
                  maxUnavailable = 1;
                };
              };
              affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
                {
                  topologyKey = "kubernetes.io/hostname";
                  labelSelector.matchLabels = {
                    "app.kubernetes.io/name" = "cloudnative-pg";
                    "app.kubernetes.io/instance" = "cloudnative-pg";
                  };
                }
              ];

              # BestEffort before HOM-52. The leader runs the instance status
              # checks that decide failovers; starved, it reports healthy
              # instances as unreachable. 14 days: leader CPU p95 0.094,
              # standbys <= 0.017; working set max 126Mi. The request is per
              # replica and the leader moves, so 50m for all three. No limits.
              resources.requests = {
                cpu = "50m";
                memory = "160Mi";
              };

              # Enable Prometheus monitoring
              monitoring = {
                # Enable PodMonitor for Prometheus scraping
                podMonitorEnabled = true;
                podMonitorAdditionalLabels = {
                  # This label is required for Prometheus to discover the operator's PodMonitor
                  release = "kube-prometheus-stack";
                };

                # Enable Grafana dashboard ConfigMap
                grafanaDashboard = {
                  create = true;
                  configMapName = "cnpg-grafana-dashboard";
                  labels = {
                    # Label for Grafana sidecar to auto-discover the dashboard
                    grafana_dashboard = "1";
                  };
                };
              };

              # Configure operator to inherit labels from Clusters to their PodMonitors
              config = {
                data = {
                  # Inherit the 'release' label from Clusters to their PodMonitors
                  INHERITED_LABELS = "release";
                  WATCH_NAMESPACE = "";
                };
              };
            };
          };
        };
    };

  perSystem = { system, ... }: {
    nixidy.crds.definitions = {
      cloudnativepg = {
        chart = self.inputs.nixhelm.chartsDerivations.${system}.cloudnative-pg.cloudnative-pg;
        outputName = "cloudnativepg-crd.nix";
      };
      barman-cloud.chart =
        self.inputs.nixhelm.chartsDerivations.${system}.cloudnative-pg.plugin-barman-cloud;
    };
  };
}
