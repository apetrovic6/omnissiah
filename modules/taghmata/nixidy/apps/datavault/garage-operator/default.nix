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
        cluster-main
        cluster-backup
        ./_block-census.nix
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
            priorityClassName = "platform-critical"; # HOM-77

            # One dashboard for both clusters; Grafana discovers the ConfigMap
            # cluster-wide by its grafana_dashboard label.
            grafanaDashboard = {
              enabled = true;
              labels.grafana_dashboard = "1";
            };

            # VMAgent uses the chart's HTTPS Service and its own metrics-reader
            # binding. Do not generate legacy Prometheus resources.
            serviceMonitor.enabled = false;
          };
        };
      };
    };

  # The chart (and its CRDs) come from nixhelm, pinned to a release.
  perSystem = { system, ... }: {
    nixidy.crds.definitions.garage-operator.chart =
      self.inputs.nixhelm.chartsDerivations.${system}.rajsinghtech.garage-operator;
  };
}
