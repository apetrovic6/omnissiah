{ self, ... }: {
  nixidy.envs.prod.apps.metallb =
    {
      charts,
      cartographa,
      ...
    }:
    {
      applications.metallb =
        let
          namespace = "metallb-system";
        in
        {
          output.path = "./metallb";
          inherit namespace;

          createNamespace = true;

          helm.releases.metallb = {
            chart = charts.metallb.metallb;
            values = {
              # BestEffort before HOM-52. The speaker answers ARP for the
              # Traefik VIP; starved, it is slow to take the VIP over. 14 days
              # per pod: speaker CPU p95 0.005, working set max 77Mi; the
              # frr-k8s controller container working set max 59Mi (it also
              # sizes the status cleaner). One request per pod is enough to
              # leave the BestEffort slice. No limits.
              speaker.resources.requests = {
                cpu = "10m";
                memory = "80Mi";
              };
              frr-k8s.frrk8s.resources.requests = {
                cpu = "10m";
                memory = "64Mi";
              };
              # The four sidecar containers of the frr-k8s DaemonSet had no
              # requests at all (HOM-141): scoring counted each as 100m/200Mi
              # on every node the DaemonSet covers (luna, sol, terra, mars,
              # phobos today). KRR 2026-12-13 (78 h, memory = max + 15 %,
              # CPU = p95), rounded up: frr 51Mi/5m -> 64Mi/5m, frr-metrics
              # 58Mi/7m -> 64Mi/10m, frr-status 42Mi/5m -> 64Mi/5m, reloader
              # 16Mi/5m -> 16Mi/5m. No limits: an OOM kill of frr drops BGP
              # sessions on that node.
              frr-k8s.frrk8s.frr.resources.requests = {
                cpu = "5m";
                memory = "64Mi";
              };
              frr-k8s.frrk8s.frrMetrics.resources.requests = {
                cpu = "10m";
                memory = "64Mi";
              };
              frr-k8s.frrk8s.frrStatus.resources.requests = {
                cpu = "5m";
                memory = "64Mi";
              };
              frr-k8s.frrk8s.reloader.resources.requests = {
                cpu = "5m";
                memory = "16Mi";
              };
              # The controller was missed in #132 (speaker/frr only). 7 days
              # of VictoriaMetrics ending 2026-12-10: CPU p95 1.6m / max
              # 1.7m, working set p95 94Mi / max 94Mi -> 10m / 128Mi. It
              # assigns every LoadBalancer IP (Traefik's VIP included);
              # BestEffort weight starves it under CI load. No limits.
              controller.resources.requests = {
                cpu = "10m";
                memory = "128Mi";
              };
            };
          };

          resources = {
            # The chart (0.16.2) renders no replicas field, so the old
            # `controller.replicas = 3` value did nothing and ArgoCD never
            # managed the live count (3). Setting it here does. One
            # controller: it has no leader election, and it only assigns
            # LoadBalancer IPs (the speakers announce them), so a restart
            # delays only new assignments. HA decision 2026-12-01.
            deployments.metallb-controller.spec.replicas = 1;

            ipAddressPools.lan-pool = {
              metadata = {
                inherit namespace;
                annotations = {
                  "argocd.argoproj.io/sync-wave" = "1";
                };
              };
              spec = {
                # Starts at .251, not .250: an unidentified LAN device has
                # 192.168.1.250 set as a static IP and answers ARP for it with a
                # randomly-changing locally-administered (privacy) MAC whenever it
                # wakes. That intermittently blackholed every *.noosphere.uk service
                # for whichever clients cached the wrong MAC. Do not put .250 back in
                # the pool unless that device has actually been found and fixed.
                addresses = [
                  cartographa.vips.pool
                ];
              };
            };

            l2Advertisements.lan-adv = {
              metadata = {
                inherit namespace;
                annotations = {
                  "argocd.argoproj.io/sync-wave" = "1";
                };
              };

              spec = {
                ipAddressPools = [ "lan-pool" ];
                interfaces = [ "enp1s0" ];
                # Only bare-metal nodes can advertise LAN VIPs; Lucius also
                # has enp1s0, so the interface restriction is not enough.
                nodeSelectors = [
                  {
                    matchExpressions = [
                      {
                        key = "kubernetes.io/hostname";
                        operator = "In";
                        values = [
                          "luna"
                          "sol"
                          "terra"
                        ];
                      }
                    ];
                  }
                ];
              };
            };
          };
        };
    };

  perSystem = { system, ... }: {
    nixidy.crds.definitions.metallb.chart =
      self.inputs.nixhelm.chartsDerivations.${system}.metallb.metallb;
  };
}
