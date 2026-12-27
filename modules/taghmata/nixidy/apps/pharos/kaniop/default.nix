{ self, ... }:
let
  crdFile = "crds/crds.yaml";
  nixidy = self.inputs.nixidy;
in
{
  nixidy.envs.prod.apps.kaniop =
    { charts, ... }:
    let
      namespace = "kaniop";
      chart = charts.pando85.kaniop;
    in
    {
      applications.kaniop-crds = {
        # Cluster-scoped CRDs: keep them where they are.
        namespace = "default";
        annotations."argocd.argoproj.io/sync-wave" = "-20";
        syncPolicy = {
          # Pruning a CRD would also delete its custom resources.
          finalSyncOpts = [ "Prune=false" ];
          syncOptions.serverSideApply = true;
        };
        yamls = [ (builtins.readFile "${chart}/${crdFile}") ];
      };

      applications.kaniop = {
        inherit namespace;
        createNamespace = true;
        annotations."argocd.argoproj.io/sync-wave" = "-10";
        # The root app does not wait for child health. Sync this app manually
        # after the CRDs are Established.
        # Manual sync, in order (CRDs → operator → Kanidm). pruneLast keeps the rendered
        # syncPolicy non-empty: an empty `syncPolicy: {}` is dropped on apply and leaves the
        # parent `apps` app permanently OutOfSync.
        syncPolicy = {
          autoSync.enable = false;
          syncOptions.pruneLast = true;
        };

        helm.releases.kaniop = {
          inherit chart;
          includeCRDs = false;
          values = {
            inherit (import ../../_pve2-pool.nix) affinity tolerations;
            priorityClassName = "best-effort-apps";
            crdApply.enabled = false;
            webhook.enabled = false;
            # 7-day usage: memory p95 53.4 Mi / max 53.6 Mi, CPU p90 0.0009
            # cores. Request keeps the operator out of BestEffort.
            resources.requests = {
              cpu = "5m";
              memory = "64Mi";
            };
          };
        };
      };
    };

  perSystem =
    { pkgs, ... }:
    let
      nixidyLib = import "${nixidy}/lib" {
        inherit pkgs;
        kubelib = nixidy.inputs.nix-kube-generators;
      };
      chart = nixidyLib.helm.downloadHelmChart {
        repo = "oci://ghcr.io/pando85/helm-charts";
        chart = "kaniop";
        version = "0.26.0";
        # Recursive Nix hash of the unpacked chart, not the OCI layer digest.
        chartHash = "sha256-1Ecz2jvxPoXT68xIteyX8piT4H4nry7ujLOdagihUHg=";
      };
    in
    {
      nixidy.charts."pando85/kaniop" = chart;
      nixidy.crds.definitions.kaniop = {
        src = chart;
        crds = [ crdFile ];
      };
    };
}
