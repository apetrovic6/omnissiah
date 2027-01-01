{ self, ... }: {
  nixidy.envs.prod.apps.garage-operator =
    {
      cartographa,
      charts,
      config,
      lib,
      vars,
      ...
    }:
    let
      namespace = "garage-operator";
      domain = config.noosphere.domain;
      garageBackup = cartographa.backup.garage;
      allBuckets = config.applications.garage-operator.resources.garageBuckets;
      knownClusterNames = map (c: c.name) (lib.attrValues garageBackup.clusters);
      unknownClusterBuckets = lib.sort lib.lessThan (
        lib.attrNames (
          lib.filterAttrs (_: b: !(lib.elem b.spec.clusterRef.name knownClusterNames)) allBuckets
        )
      );

      cluster-main = import ./_cluster-main {
        inherit
          config
          lib
          namespace
          domain
          vars
          ;
        inherit (self.lib) sccacheCiKey;
        offsiteBackup = garageBackup.clusters.main;
      };
      cluster-backup = import ./_cluster-backup {
        inherit
          config
          lib
          namespace
          domain
          vars
          ;
        offsiteBackup = garageBackup.clusters.backup;
      };
    in
    {
      imports = [
        cluster-main
        cluster-backup
        ./_block-census.nix
      ];

      # Eval-time bucket completeness check (HOM-250, HOM-263): every rendered
      # GarageBucket on every cluster must be explicitly classified in
      # cartographa.backup.garage.clusters.<c>.{buckets,skipBuckets}, with no
      # overlap and no stale entries.
      nixidy.assertions = [
        {
          assertion = unknownClusterBuckets == [ ];
          message = "garage-operator: GarageBuckets belong to a cluster missing from cartographa.backup.garage.clusters: ${lib.concatStringsSep ", " unknownClusterBuckets}";
        }
      ]
      ++ lib.concatLists (
        lib.mapAttrsToList (
          clusterKey: cluster:
          let
            renderedForCluster = lib.sort lib.lessThan (
              lib.attrNames (lib.filterAttrs (_: b: b.spec.clusterRef.name == cluster.name) allBuckets)
            );
            overlap = lib.filter (b: lib.elem b cluster.skipBuckets) cluster.buckets;
            classified = lib.sort lib.lessThan (cluster.buckets ++ cluster.skipBuckets);
            unclassified = lib.filter (b: !(lib.elem b classified)) renderedForCluster;
            stale = lib.filter (b: !(lib.elem b renderedForCluster)) classified;
          in
          [
            {
              assertion = overlap == [ ];
              message = "garage-operator: cartographa.backup.garage.clusters.${clusterKey} lists buckets in both buckets and skipBuckets: ${lib.concatStringsSep ", " overlap}";
            }
            {
              assertion = unclassified == [ ];
              message = "garage-operator: GarageBuckets on ${cluster.name} are unclassified in cartographa.backup.garage.clusters.${clusterKey}.{buckets,skipBuckets}: ${lib.concatStringsSep ", " unclassified}";
            }
            {
              assertion = stale == [ ];
              message = "garage-operator: cartographa.backup.garage.clusters.${clusterKey}.{buckets,skipBuckets} names buckets not rendered on ${cluster.name}: ${lib.concatStringsSep ", " stale}";
            }
          ]
        ) garageBackup.clusters
      );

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
