# Configuration of the charts RKE2 itself installs (Calico, CoreDNS, Multus,
# Traefik), as HelmChartConfig objects that RKE2's helm controller merges into
# its own releases.
{ self, ... }: {
  nixidy.envs.prod.apps.rke2-config =
    {
      config,
      cartographa,
      ...
    }:
    let
      domain = config.noosphere.domain;

      # The LAN's Blocky resolvers; CoreDNS' forward picks among them and skips
      # one that stops answering (its health checks), so a Blocky restart
      # never breaks lookups from pods.
      lanResolvers = builtins.concatStringsSep " " cartographa.lan.resolvers;

      # `<machine>.omnissiah.internal` for every address in cartographa, answered
      # by CoreDNS itself (below). ExternalName Services point Traefik at these
      # (_modules/ingress.nix `outside`), so routing to a machine outside the
      # cluster never depends on the LAN resolvers. The joiner carries the indentation
      # the lines need inside the YAML block below; interpolated text is not
      # re-indented by Nix. `omnissiah.internal` here and in the zone below is
      # cartographa's lan.domain, spelled out (modules/cartographa/_chart.nix).
      machineHosts = builtins.concatStringsSep "\n          " (
        map (name: "${cartographa.hosts.${name}.ip} ${name}.omnissiah.internal") (
          builtins.attrNames cartographa.hosts
        )
      );
    in
    {
      applications.calico-config = {
        namespace = "kube-system";
        output.path = "./calico";

        yamls = [
          ''
            apiVersion: helm.cattle.io/v1
            kind: HelmChartConfig
            metadata:
              name: rke2-calico
              namespace: kube-system
            spec:
              valuesContent: |-
                installation:
                  calicoNetwork:
                    # Pin the pod MTU rather than letting Felix auto-detect it.
                    # Calico's default mtuIfacePattern does not match servitor's
                    # "end0" (the Amlogic meson driver's name), so detection failed
                    # there and fell back to 1410 while every other node computed
                    # 1450. Mixed MTUs across the VXLAN overlay are a PMTU black
                    # hole: small packets pass, full-size ones are dropped, and TCP
                    # only finds out by timing out.
                    mtu: 1450
                    # The node's address is its Kubernetes InternalIP, never the
                    # first interface Calico happens to find. With the default
                    # firstFound, luna's CI slot tap (vm-eph-1, 10.99.2.1/24;
                    # HOM-32) won on 2026-11-29: calico-node switched luna's IP to
                    # 10.99.2.1 and rebuilt vxlan.calico on the tap, and pod
                    # traffic to luna broke until the slot stopped. firstFound
                    # skips only a fixed name list (docker, veth, dummy, ...), so
                    # any new interface could do the same.
                    nodeAddressAutodetectionV4:
                      kubernetes: NodeInternalIP
                  # BestEffort before HOM-52: calico-node stalled up to 25% on
                  # CPU pressure while CI slots saturated luna on 2026-11-30,
                  # and a starved Felix delays every pod's network setup. 14
                  # days: calico-node CPU p95 0.027, max 0.042, working set
                  # p95 107Mi, max 164Mi; typha CPU p95 0.002, working set max
                  # 79Mi. No limits. The chart copies `installation` verbatim
                  # into the Installation CR; componentResources is deprecated
                  # (operator 1.42) in favour of these overrides.
                  calicoNodeDaemonSet:
                    spec:
                      template:
                        spec:
                          containers:
                            - name: calico-node
                              resources:
                                requests:
                                  cpu: 50m
                                  memory: 128Mi
                  typhaDeployment:
                    spec:
                      template:
                        spec:
                          containers:
                            - name: calico-typha
                              resources:
                                requests:
                                  cpu: 10m
                                  memory: 64Mi
                  # No memory request before HOM-141: the scheduler's scoring
                  # counted it as 100m/200Mi. KRR 2026-12-13 (78 h of
                  # VictoriaMetrics, memory = max + 15 %, CPU = p95): 321Mi /
                  # 11m -> 384Mi / 15m. No limits. Same Installation CR
                  # override mechanism as calico-node/typha above
                  # (calicoKubeControllersDeployment field of the Installation
                  # CR, present in operator 1.42).
                  calicoKubeControllersDeployment:
                    spec:
                      template:
                        spec:
                          containers:
                            - name: calico-kube-controllers
                              resources:
                                requests:
                                  cpu: 15m
                                  memory: 384Mi
                # HOM-77. Top-level: the tigera-operator pod only.
                priorityClassName: platform-critical
                # The tigera-operator pod itself (top-level chart value, not
                # part of the Installation CR). No memory request before
                # HOM-141. KRR 2026-12-13: 269Mi / 8m -> 384Mi / 10m. It
                # reconciles every Calico component; no limits, an OOM kill
                # stalls CNI reconciliation. Runs on mars today.
                resources:
                  requests:
                    cpu: 10m
                    memory: 384Mi
          ''
        ];
      };

      applications.coredns-config = {
        namespace = "kube-system";
        output.path = "./coredns";

        yamls = [
          ''
            apiVersion: helm.cattle.io/v1
            kind: HelmChartConfig
            metadata:
              name: rke2-coredns
              namespace: kube-system
            spec:
              valuesContent: |-
                # The chart's 128Mi limit left little room: 95Mi peak (HOM-141).
                # The other chart defaults (100m CPU, 128Mi request) stay.
                resources:
                  limits:
                    memory: 256Mi
                # Keep one of the two CoreDNS replicas up during drains (HOM-77).
                # rke2-coredns 1.50.804 emits spec straight from this map
                # (templates/poddisruptionbudget.yaml), so no `enabled` key.
                podDisruptionBudget:
                  maxUnavailable: 1
                servers:
                - zones:
                  - zone: .
                  port: 53
                  plugins:
                  - name: errors
                  - name: health
                    configBlock: |-
                      lameduck 10s
                  - name: ready
                  - name: kubernetes
                    parameters: cluster.local cluster.local in-addr.arpa ip6.arpa
                    configBlock: |-
                      pods insecure
                      fallthrough in-addr.arpa ip6.arpa
                      ttl 30
                  - name: prometheus
                    parameters: 0.0.0.0:9153
                  - name: forward
                    parameters: . /etc/resolv.conf
                  - name: cache
                    parameters: 30
                  - name: loop
                  - name: reload
                  - name: loadbalance
                - zones:
                  - zone: noosphere.uk
                  port: 53
                  plugins:
                  - name: errors
                  # - name: hosts
                  #   configBlock: |-
                  #     192.168.1.240 forge.noosphere.uk
                  #     fallthrough
                  - name: cache
                    parameters: 30
                  - name: forward
                    parameters: . ${lanResolvers}
                # Split-horizon for the Caddy LAB_DOMAIN zone, the same way noosphere.uk
                # is pinned above, for one concrete reason: Alertmanager publishes to
                # https://ntfy.ugalabugala.org (machines/cerberus/ntfy.nix), and that name
                # must answer 192.168.1.105 from inside a pod. Measured on 2026-11-06:
                #   dig @192.168.1.105 ntfy.ugalabugala.org -> 192.168.1.105   (Blocky
                #     answers; CoreDNS' `forward . /etc/resolv.conf` lands
                #     on the same servers because rke2 gives the coredns pod the node's
                #     resolvers)
                #   dig @1.1.1.1 ha.ugalabugala.org          -> 152.53.34.16   (the VPS)
                # So it would work only because every node's resolver is a LAN Blocky, and
                # this lab has already lost that once: cerberus ran NetworkManager and
                # networkd on one NIC at the same time and "both pushed the router's DNS
                # onto the link", while machines/cerberus/configuration.nix documents that
                # the router and 9.9.9.9 answer these names with the VPS. A node handed
                # DHCP DNS again would silently start sending a pod's ugalabugala.org
                # lookups to the public answer, and the alert webhook would go to the VPS
                # instead of to ntfy. Pinned, the zone does not depend on that.
                - zones:
                  - zone: ${cartographa.lab.domain}
                  port: 53
                  plugins:
                  - name: errors
                  - name: cache
                    parameters: 30
                  - name: forward
                    parameters: . ${lanResolvers}
                # The clan's machines by name, from cartographa, answered here and
                # nowhere else: the targets of ExternalName Services. `.internal`
                # is the TLD reserved for private use, so it can never shadow a
                # public name. No fallthrough: an unknown machine is NXDOMAIN.
                - zones:
                  - zone: omnissiah.internal
                  port: 53
                  plugins:
                  - name: errors
                  - name: hosts
                    configBlock: |-
                      ${machineHosts}
          ''
        ];
      };

      applications.multus-config = {
        namespace = "kube-system";
        output.path = "./multus";

        yamls = [
          ''
            apiVersion: helm.cattle.io/v1
            kind: HelmChartConfig
            metadata:
              name: rke2-multus
              namespace: kube-system
            spec:
              valuesContent: |-
                rke2-whereabouts:
                  enabled: true
                  # HOM-77. The reconciler falls back to the same value.
                  priorityClassName: platform-critical
                # BestEffort before HOM-52: the multus meta-plugin answers
                # every pod's CNI ADD on all five nodes. 7 days of
                # VictoriaMetrics ending 2026-12-10, per pod: CPU p95
                # <= 1.5m / max 1.8m, working set p95 <= 7Mi / max 7.4Mi
                # -> 10m / 16Mi (the survey's floor). The whereabouts
                # daemonset already requests 100m / 100Mi from the chart.
                # The chart's pod.resources is disabled by default and
                # carries 250m/128Mi requests plus 2000m/1024Mi limits;
                # enable it with our requests and drop the limits (null
                # deletes the default key): no CPU limits per HOM-52, and
                # a memory limit on the CNI meta-plugin risks OOM kills
                # during pod setup.
                pod:
                  resources:
                    enabled: true
                    multus:
                      requests:
                        cpu: 10m
                        memory: 16Mi
                      limits: null
          ''
        ];
      };

      applications.snapshot-controller-config = {
        namespace = "kube-system";
        output.path = "./snapshot-controller";

        yamls = [
          ''
            apiVersion: helm.cattle.io/v1
            kind: HelmChartConfig
            metadata:
              name: rke2-snapshot-controller
              namespace: kube-system
            spec:
              valuesContent: |-
                # BestEffort before HOM-52. 7 days of VictoriaMetrics ending
                # 2026-12-10: CPU p95 1.0m / max 9.5m (snapshot bursts),
                # working set p95 21Mi / max 30Mi -> 10m / 32Mi. It creates
                # every VolumeSnapshot on the cluster (Longhorn backups
                # included). No limits. The chart's conversion webhook is
                # disabled (webhook.enabled=false), so only the controller
                # Deployment needs requests.
                controller:
                  priorityClassName: platform-critical # HOM-77
                  resources:
                    requests:
                      cpu: 10m
                      memory: 32Mi
          ''
        ];
      };

      # ArgoCD itself is installed by RKE2's autoDeployCharts (modules/stc/_taghmata.nix,
      # argo-cd chart 10.9.6, bootstrap HelmChart argo-cd in kube-system). This
      # HelmChartConfig merges into that release exactly like calico-config and
      # ingress-traefik-load-balancer-config do for rke2's own charts, so the
      # requests stay in GitOps and no host toplevel changes.
      applications.argocd-config = {
        namespace = "kube-system";
        output.path = "./argocd";

        yamls = [
          ''
            apiVersion: helm.cattle.io/v1
            kind: HelmChartConfig
            metadata:
              name: argo-cd
              namespace: kube-system
            spec:
              valuesContent: |-
                # BestEffort before HOM-52: application-controller stalled up
                # to 57% on CPU pressure while CI slots saturated luna on
                # 2026-11-30 (the worst of any infra pod). 7 days of
                # VictoriaMetrics ending 2026-12-10 (CPU = 5m rate, memory =
                # working set, per pod), p95 / max:
                #   application-controller  181m / 373m,  1379Mi / 1622Mi
                #   repo-server              49m /  57m,    72Mi /  121Mi
                #   server                    1m /   2m,    42Mi /   43Mi
                #   redis                     3m /   3m,    40Mi /   40Mi
                #   applicationset            1m /   2m,    41Mi /   43Mi
                #   notifications             1m /   2m,    38Mi /   41Mi
                #   dex                       0m /   0m,    29Mi /   29Mi
                # The controller keeps the survey's 300m: above today's p95 for
                # cgroup weight under contention (it is the pod that starved
                # worst). Its 1536Mi covers the p99 (1353Mi, 2026-12-10..28,
                # HOM-141), not a full resync (2295Mi peak). repo-server's
                # 128Mi covers its 121Mi peak (manifest generation spikes);
                # the rest sit just above p95.
                # No CPU limits anywhere, no memory limits either: an OOM kill
                # of the controller or repo-server stops every sync.
                # HOM-77 PR 3a: the whole ArgoCD plane as `platform` (Never).
                # Chart 10.9.6 global.priorityClassName reaches every component
                # (application-controller StatefulSet included); it never
                # preempts app pods to reschedule itself on a full node.
                global:
                  priorityClassName: platform
                controller:
                  resources:
                    requests:
                      cpu: 300m
                      memory: 1536Mi
                repoServer:
                  resources:
                    requests:
                      cpu: 50m
                      memory: 128Mi
                server:
                  resources:
                    requests:
                      cpu: 10m
                      memory: 64Mi
                redis:
                  resources:
                    requests:
                      cpu: 10m
                      memory: 64Mi
                applicationSet:
                  resources:
                    requests:
                      cpu: 10m
                      memory: 64Mi
                notifications:
                  resources:
                    requests:
                      cpu: 10m
                      memory: 64Mi
                dex:
                  resources:
                    requests:
                      cpu: 10m
                      memory: 32Mi
          ''
        ];
      };

      applications.ingress-traefik-load-balancer-config = {
        namespace = "kube-system";
        output.path = "./traefik";

        yamls = [
          ''
            apiVersion: helm.cattle.io/v1
            kind: HelmChartConfig
            metadata:
              name: rke2-traefik
              namespace: kube-system
            spec:
              valuesContent: |-
                service:
                  # Traefik chart v40 (rke2-traefik 40.1.010+) renders the Service
                  # spec straight from `service.spec`; a top-level `service.type` is
                  # silently ignored, so the Service falls back to ClusterIP and the
                  # MetalLB VIP -- and all external ingress -- disappears.
                  spec:
                    type: LoadBalancer
                  annotations:
                    metallb.io/allow-shared-ip: "noosphere"
                    metallb.io/loadBalancerIPs: "${cartographa.vips.traefik}"

                # HOM-77: every web app is reached through it. The DaemonSet
                # rolls one node at a time.
                priorityClassName: platform-critical

                # BestEffort before HOM-52. Traefik is on the ncps data path
                # (Garage -> ncps -> Traefik), so the CPU request is above p95
                # for weight under contention. 14 days per pod: CPU p95 0.055,
                # max 0.17; working set p95 90Mi, max 251Mi. No limits.
                resources:
                  requests:
                    cpu: 100m
                    memory: 160Mi

                providers:
                  kubernetesGateway:
                    enabled: true
                  # Lets an Ingress route to a machine outside the cluster through
                  # an ExternalName Service (_modules/ingress.nix `outside`). Off by
                  # default because whoever can create Services can then point
                  # Traefik at any host it reaches; here only ArgoCD does.
                  kubernetesIngress:
                    allowExternalNameServices: true

                # Traefik v3 cuts any request whose body takes longer than
                # 60 s to arrive (entrypoint readTimeout default). CI uploads
                # to ncps come in through Caddy on cerberus to this
                # entrypoint, and a large NAR doesn't fit: rust-app-template's
                # 3.6 GiB archetypes-deps failed five PUTs at exactly 60 s
                # (ncps: "context canceled", Caddy: 502), so every PR run
                # compiled it again (2026-12-04). 30 m matches Caddy's
                # write_idle on cerberus. Responses are unaffected:
                # writeTimeout stays at its default, none.
                ports:
                  websecure:
                    transport:
                      respondingTimeouts:
                        readTimeout: 30m
          ''

          ''
            apiVersion: networking.k8s.io/v1
            kind: Ingress
            metadata:
              name: argocd-ip-root
              namespace: argocd
              annotations:
                traefik.ingress.kubernetes.io/router.entrypoints: websecure
                cert-manager.io/cluster-issuer: letsencrypt-cloudflare
                glance/name: ArgoCD
                glance/icon:  di:argo-cd
                glance/url:  https://argocd.${domain}
                glance/description: "CD Tool"
                glance/id: argocd
                glance/parent: argocd
                category: platform
            spec:
              ingressClassName: traefik
              tls:
                - secretName: argocd-tls
                  hosts:
                    - argocd.${domain}
              rules:
                - host: argocd.${domain}
                  http:
                    paths:
                      - path: /
                        pathType: Prefix
                        backend:
                          service:
                            name: argo-cd-argocd-server
                            port:
                              number: 80
          ''
        ];
      };
    };

  perSystem = { system, ... }: {
    # Traefik is installed by RKE2; only its CRD options are needed here.
    nixidy.crds.definitions.traefik.chart =
      self.inputs.nixhelm.chartsDerivations.${system}.traefik.traefik;
  };
}
