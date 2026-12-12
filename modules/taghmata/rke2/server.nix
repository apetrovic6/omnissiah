{ self, ... }: {
  flake.nixosModules.taghmata =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (lib)
        mkIf
        mkEnableOption
        mkOption
        types
        ;
      cfg = config.services.imperium.taghmata.rke2.server;
    in
    {
      options.services.imperium.taghmata.rke2.server = {
        enable = mkEnableOption "Enable RKE2 (Server role) on this node";

        clusterName = mkOption {
          type = types.str;
          default = "";
          description = ''
            Logical name for the cluster
          '';
        };

        tokenFile = mkOption {
          type = types.nullOr types.path;
          default = null;
          description = "Path to the token file";
        };

        serverAddr = mkOption {
          type = types.str;
          default = "";
          description = "Optional RKE2 server URL for this node to join (e.g. https://first-server.lan:9345).";
        };

        cni = mkOption {
          type = types.enum [
            "canal"
            "calico"
            "cilium"
            "flannel"
            "none"
          ];
          default = "calico";
          description = "CNI plugin RKE2 should deploy.";
        };

        multus = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Enable Multus CNI as a meta-plugin alongside the primary CNI.
            When true, RKE2 is started with `--cni=multus,<primary-cni>`
            instead of `--cni=<primary-cni>`.
          '';
        };

        extraFlags = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Extra flags passed to the rke2-server process.";
        };

        apiserverMemoryRequest = mkOption {
          type = types.nullOr types.str;
          # Used 2.4-2.7 GiB before GOMEMLIMIT (2026-12-01); 2Gi once nodes
          # have room for it.
          default = "1536Mi";
          description = ''
            Memory request of this node's kube-apiserver static pod, or null
            for rke2's default (1Gi). A static pod is admitted at kubelet
            restart like any pod: keep the node's summed requests under its
            allocatable before raising it.
          '';
        };

        nodeLabels = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [
            "role=server"
            "cluster=taghmata-primus"
          ];
          description = ''
            Additional node labels in "key=value" form. These end up as
            Kubernetes node labels via services.rke2.nodeLabel.
          '';
        };

        nodeTaints = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "node-role.kubernetes.io/control-plane=:NoSchedule" ];
          description = ''
            Optional taints in the usual "key=value:Effect" format, forwarded
            to services.rke2.nodeTaint.
          '';
        };

        nodeIP = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "192.168.1.44";
          description = ''
            Address to advertise as this node's InternalIP, and the one its
            etcd and serving certificates are issued for. Unset, rke2 picks
            an address at every start and reissues the certificates for
            whatever it found: after mars came up on a DHCP address
            (2026-12-12) its etcd peer certificate named only that address,
            and the other members rejected it once .44 was back.
          '';
        };

        manifests = mkOption {
          # We just pass this straight through to services.rke2.manifests
          type = types.attrsOf types.attrs;
          default = { };
          description = ''
            RKE2 server-side manifests (forwarded to services.rke2.manifests).

            Example:

              manifests.argocd = {
                enable = true;
                source = ./manifests/argocd.yaml;
              };
          '';
        };

        openFirewall = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether to open the standard RKE2 ports in the firewall on this node.

            This opens:

              - 6443  (Kubernetes API)
              - 9345  (RKE2 supervisor)
              - 2379, 2380, 2381 (etcd)
              - 10250 (kubelet metrics, for metrics-server)
              - UDP 8472 (Flannel VXLAN, if using canal/flannel)

            Port 2381 (etcd metrics) is not opened globally: it is scoped to
            the LAN (see the firewall rule in the config below), since
            `--etcd-expose-metrics=true` binds it to 0.0.0.0 as read-only,
            unauthenticated metrics.

            See https://docs.rke2.io/install/requirements for details.
          '';
        };
      };

      config = mkIf cfg.enable {
        services.rke2 = {
          enable = true;
          serverAddr = cfg.serverAddr;
          role = "server";
          cni = if cfg.multus then null else cfg.cni;

          nodeName = config.networking.hostName;
          nodeIP = cfg.nodeIP;
          nodeLabel = cfg.nodeLabels;
          nodeTaint = cfg.nodeTaints;

          tokenFile = cfg.tokenFile;
          extraFlags =
            cfg.extraFlags
            # rke2 fills every key not given here from its defaults.
            ++ lib.optional (
              cfg.apiserverMemoryRequest != null
            ) "--control-plane-resource-requests=kube-apiserver-memory=${cfg.apiserverMemoryRequest}"
            ++ (lib.optional cfg.multus "--cni=multus,${cfg.cni}");

          manifests = cfg.manifests;
          gracefulNodeShutdown = {
            enable = true;
            shutdownGracePeriod = "1m30s";
          };
        };

        networking.firewall = mkIf cfg.openFirewall (
          let
            # 2381 (etcd metrics) is read-only and unauthenticated once
            # --etcd-expose-metrics=true binds it to 0.0.0.0, so do not open it
            # globally via allowedTCPPorts. Scope it to the LAN, where the
            # cluster nodes live (VMAgent may reschedule across them), rather
            # than to every source. The nftables/iptables split mirrors
            # node-exporter.nix (an IPv4 source is a parse error for ip6tables).
            etcdMetricsLanRule =
              if config.networking.nftables.enable then
                {
                  extraInputRules = ''
                    ip saddr ${self.lib.lan.cidr} tcp dport 2381 accept comment "etcd-metrics"
                  '';
                }
              else
                {
                  extraCommands = ''
                    iptables -w -A nixos-fw -p tcp --dport 2381 -s ${self.lib.lan.cidr} -m comment --comment etcd-metrics -j nixos-fw-accept
                  '';
                };
          in
          {
            allowedTCPPorts = [
              80
              443
              6443 # Kubernetes API
              9345 # RKE2 supervisor API
              2379 # etcd client
              2380 # etcd peer
              # 2381 (etcd metrics) is scoped to the LAN above, not opened
              # globally.
              10250 # kubelet metrics
              9100 # node-exporter metrics
              5473
              9098
              9099
              7946
            ];

            # Canal/flannel VXLAN (only needed for those CNIs)
            allowedUDPPorts = [
              8472
              4789
              7946
            ];
          }
          // etcdMetricsLanRule
        );
      };
    };
}
