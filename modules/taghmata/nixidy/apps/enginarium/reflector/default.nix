{ ... }: {
  nixidy.envs.prod.apps.reflector =
    { charts, ... }:
    let
      namespace = "reflector";
      pve2Pool = import ../../_pve2-pool.nix;
    in
    {
      applications.reflector = {
        inherit namespace;
        createNamespace = true;

        helm.releases.reflector = {
          chart = charts.emberstack.reflector;
          values = {
            inherit (pve2Pool) tolerations affinity;
            priorityClassName = "best-effort-apps";
            # BestEffort before HOM-52. 7 days of VictoriaMetrics ending
            # 2026-12-10: CPU p95 2.1m / max 3.3m, working set p95 395Mi /
            # max 398Mi. Reflector caches every reflected Secret/ConfigMap
            # cluster-wide, so the memory request is the p95 rounded up to
            # 512Mi, well above the small-controller floor. No limits: it
            # runs on terra, and an OOM kill drops every reflected copy.
            resources.requests = {
              cpu = "10m";
              memory = "512Mi";
            };
          };
        };
      };
    };
}
