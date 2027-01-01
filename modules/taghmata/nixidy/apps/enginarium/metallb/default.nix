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
              # per pod: CPU p95 0.005, working set max 77Mi. No limits.
              speaker.resources.requests = {
                cpu = "10m";
                memory = "80Mi";
              };
              # HOM-77: without the speakers the Traefik VIP is not announced.
              speaker.priorityClassName = "platform-critical";
              controller.priorityClassName = "platform-critical";
              # L2 only: no BGPPeer, BGPAdvertisement or FRRConfiguration exists
              # (checked live 2026-12-28, HOM-141), so frr-k8s ran idle on five
              # nodes for 1424Mi of requests. Turn it back on before adding BGP.
              frrk8s.enabled = false;
              # The controller was missed in #132 (speaker only). 7 days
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
