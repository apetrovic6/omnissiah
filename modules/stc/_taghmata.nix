# Taghmata, the RKE2 cluster.
#
# Two roles, and a machine may hold either or both:
#
#   fabricator  runs the control plane: RKE2 server, etcd, the ArgoCD chart,
#               the cluster's secret generators
#   skitarii    takes workloads: the storage helpers Longhorn and the NFS CSI
#               driver need on the host
#
# What a machine runs follows from the roles it holds:
#
#   fabricator + skitarii   RKE2 server that also schedules workloads
#   fabricator              RKE2 server, tainted so nothing else lands on it
#   skitarii                RKE2 agent
#
# Roles are assigned by the machine tags of the same name in
# inventory/machines.nix. Turning a control-plane/worker machine into a plain
# worker is therefore removing its `fabricator` tag. That is only the target
# state: on the machine itself the node still has to be drained, its etcd
# member removed and its server state cleared before it rejoins as an agent.
{ lib, ... }:
let
  inherit (lib)
    mkOption
    types
    optional
    optionalAttrs
    concatMapStrings
    filter
    filterAttrs
    attrNames
    attrValues
    head
    ;

  clusterName = "taghmata-omnissiah";
  supervisorPort = 9345;

  holds =
    roles: role: machine:
    (roles.${role}.machines or { }) ? ${machine.name};

  # Where a node registers with the cluster: the address set on the
  # fabricator role, or else the founder's.
  joinAddressOf =
    self: roles:
    let
      fabricators = roles.fabricator.machines or { };
      explicit = (head (attrValues fabricators)).settings.joinAddress;
      founders = attrNames (filterAttrs (_: machine: machine.settings.founder) fabricators);
    in
    if explicit != null then
      explicit
    else
      "https://${self.lib.hosts.${head founders}.ip}:${toString supervisorPort}";

  # What every node needs, whichever roles it holds. Imported exactly once per
  # machine: by fabricator, or by skitarii on a machine that is not one.
  common =
    {
      pkgs,
      config,
      self,
      ...
    }:
    {
      imports = [
        self.nixosModules.noosphere
        self.nixosModules.taghmata
      ];

      # The cluster's node-exporter DaemonSet reads textfile metrics from
      # /host/root/var/lib/node-exporter-textfile (prometheus-stack node-exporter
      # args, docs/manual.md "Backups"). NixOS node_exporter is off on RKE2 nodes
      # (modules/rites/node-exporter.nix), so its tmpfiles rule is not applied
      # here; create the directory on every RKE2 node, including lucius, so the
      # DaemonSet's textfile collector finds it. A missing directory sets
      # node_textfile_scrape_error and pages (NodeTextFileCollectorScrapeError).
      systemd.tmpfiles.rules = [
        "d ${config.services.imperium.nodeExporter.textfileDirectory} 0755 root root -"
      ];

      # HOM-179: a frozen node reboots itself instead of waiting for a human
      # (HOM-60: NIC hangs). systemd pings /dev/watchdog every 30s at runtime;
      # if it stops, the hardware resets the machine. RebootWatchdogSec covers
      # a shutdown that hangs. Bare metal gets /dev/watchdog from iTCO_wdt;
      # the Proxmox VMs need a virtual i6300esb device.
      systemd.settings.Manager = {
        RuntimeWatchdogSec = "30s";
        RebootWatchdogSec = "10min";
      };

      nixpkgs.overlays = [ self.overlays.rke2 ];

      services.rke2.package = pkgs."rke2_${import ../taghmata/rke2/_version.nix}";

      # Calico's VXLAN traffic arrives on an interface other than the one the
      # route table would pick for the source address, so strict reverse-path
      # filtering drops it.
      boot.kernel.sysctl = {
        "net.ipv4.conf.all.rp_filter" = 0;
        "net.ipv4.conf.default.rp_filter" = 0;
      };

      # Spegel first, then zot's pull-through cache for docker.io and ghcr.io,
      # then the registry itself (rke2/rke2-registry-cache.nix, HOM-121).
      # Harbor's docker_cache, and with it the cycles that kept ghcr.io (CNPG)
      # off the mirror, are gone: images any node has come from peers whatever
      # is down.
      services.imperium.taghmata.rke2.registryCache.enable = true;
    };
in
{
  _class = "clan.service";
  manifest.name = "taghmata";
  manifest.readme = "The taghmata RKE2 cluster: control-plane (fabricator) and workload (skitarii) nodes.";

  roles.fabricator = {
    description = "Control plane: RKE2 server and etcd member. Tainted unless the machine is also skitarii.";

    interface.options = {
      founder = mkOption {
        type = types.bool;
        default = false;
        description = ''
          The node that initialised the cluster. It is the one server with no
          join address, and where the others register unless `joinAddress` is
          set. Set it on one machine.
        '';
      };

      joinAddress = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "https://192.168.1.240:9345";
        description = ''
          Supervisor address every other node registers with. Set it on the
          role, not on a machine. Default: the founder's address.

          It has to be set before the founder stops being a fabricator: a
          worker does not serve the supervisor port.
        '';
      };

      apiVipInterface = mkOption {
        type = types.str;
        example = "enp1s0";
        description = ''
          The machine's LAN interface, the one with its node IP: keepalived
          announces the Kubernetes API VIP (cartographa vips.k8sApi) there. Set
          it per machine. It changes when a VM moves hypervisor (mars went from
          ens18 to enp5s0 on titan).
        '';
      };
    };

    perInstance =
      {
        settings,
        machine,
        roles,
        ...
      }:
      let
        worksToo = holds roles "skitarii" machine;
      in
      {
        nixosModule =
          {
            config,
            pkgs,
            self,
            ...
          }:
          let
            vip = self.lib.vips.k8sApi;
            nodeIP = self.lib.hosts.${machine.name}.ip;
            peers = map (name: self.lib.hosts.${name}.ip) (
              filter (name: name != machine.name) (attrNames roles.fabricator.machines)
            );
            tls = "/var/lib/rancher/rke2/server/tls";
            # Anonymous requests get 401 (RKE2 turns anonymous auth off), so
            # ask as RKE2's own admin client, as root: the key is 0600 root.
            apiserverReady = pkgs.writeShellScript "kube-apiserver-ready" ''
              exec ${lib.getExe pkgs.curl} -sf --max-time 2 \
                --cacert ${tls}/server-ca.crt \
                --cert ${tls}/client-admin.crt --key ${tls}/client-admin.key \
                -o /dev/null https://127.0.0.1:6443/readyz
            '';
          in
          {
            imports = [
              common
              self.nixosModules.reliquary
              self.nixosModules.etcd-snapshot-backup
              self.nixosModules.rke2-breakglass-check
            ];

            # A machine that is only a fabricator has none of skitarii's
            # NetworkManager exclusions, and needs this one.
            #
            # base turns on NetworkManager and clan-core turns on systemd-networkd,
            # so without it both run DHCP on the NIC and lease two different
            # addresses. The etcd peer cert gets the primary one while outbound
            # traffic leaves from the other, and the existing members reject the
            # join with `tls: "<ip>" does not match`. networkd alone owns the
            # wired link.
            #
            # Not networking.networkmanager.unmanaged: that lands in the main
            # NetworkManager.conf, and the rke2 module's conf.d/rke2-canal.conf
            # sets unmanaged-devices again, which replaces rather than merges.
            # This file sorts after it and appends with `+=`, keeping the CNI
            # exclusions.
            environment.etc = optionalAttrs (!worksToo) {
              "NetworkManager/conf.d/rke2-wired.conf".text = ''
                [keyfile]
                unmanaged-devices+=type:ethernet
              '';
            };

            services.rke2.autoDeployCharts.argo-cd = {
              enable = true;
              name = "argo-cd";
              repo = "https://argoproj.github.io/argo-helm";
              version = "10.9.6";
              hash = "sha256-btqQvdGN5ThRHJuayhynunocpbkZ9ZhxTQ6RzXFV0Rk=";
              createNamespace = true;
              targetNamespace = "argocd";

              values = {
                configs = {
                  cm = {
                    url = "https://argocd.${config.noosphere.domain}";
                    "oidc.config" = ''
                      name: PocketID
                      issuer: https://${config.noosphere.sso.url}
                      clientID: $argo-oidc:client-id
                      clientSecret: $argo-oidc:client-secret
                      # Public PKCE client for `argocd login --sso` and the
                      # mobile app (pharos/clients.nix `argocd-cli`).
                      cliClientID: argocd-cli
                      enablePKCEAuthentication: false
                      requestedScopes:
                        - openid
                        - profile
                        - email
                        - groups
                      logoutURL: https://${config.noosphere.sso.url}/api/oidc/end-session
                    '';
                  };

                  params = {
                    "server.insecure" = true;
                  };

                  rbac = {
                    "policy.default" = "";
                    scopes = "[groups]";
                    "policy.csv" = ''
                      g, ArgoCDAdmins, role:admin
                      g, ArgoCDUsers, role:readonly
                    '';
                  };
                };
              };
            };

            services.imperium.taghmata.rke2.server = {
              enable = true;
              inherit clusterName;
              cni = "calico";
              multus = true;
              # Pinned to the machine's address in modules/cartographa/_chart.nix
              # (see the option). Changing it rewrites rke2's config and
              # restarts rke2-server: one fabricator at a time.
              nodeIP = self.lib.hosts.${config.networking.hostName}.ip;
              nodeLabels = [
                "role=control-plane"
                "cluster=${clusterName}"
              ];

              extraFlags = [
                # Expose etcd metrics on 0.0.0.0:2381 instead of the default
                # 127.0.0.1:2381, so VMAgent can scrape them (etcd-metrics,
                # HOM-214). Read-only, unauthenticated metrics; the NixOS
                # firewall keeps 2381 scoped to the LAN (rke2/server.nix).
                # Changing this flag rewrites the rke2-server unit and restarts
                # etcd + the control plane on every fabricator at its next
                # deploy: roll out one node at a time (docs/manual.md "etcd
                # metrics", report ~/.herdr/notes/etcd-metrics.md).
                "--etcd-expose-metrics=true"
                "--ingress-controller=traefik"
                # kube-apiserver ran at 2.4-2.7 GiB RSS on every server
                # (2026-12-01) with no Go memory limit: a ~1.0 GB live heap
                # left to double under GOGC=100. The limit makes the GC run
                # earlier. Watch go_memstats_heap_alloc_bytes after a change:
                # a live heap near the limit costs GC CPU (mars has 2 vCPU).
                # Its request: rke2.server.apiserverMemoryRequest, per node.
                #
                # 1800MiB became that trap by 2026-12-14 (HOM-226): heap
                # 1.65 GiB plus ~10k goroutine stacks reached the limit, the
                # GC ran 1.3x/s on terra and phobos (0.05x/s on mars, just
                # under it) at the same 15 MiB/s allocation rate, and the
                # apiservers burned 2.7 (terra) and 1.8 (phobos, 2 vCPU) cores
                # at ~25 req/s. 2400MiB gives ~600 MiB of GC headroom; RSS can
                # grow by that much (phobos has ~1.6 GiB available of 4.8).
                # Changing it restarts rke2-server: one server at a time.
                "--kube-apiserver-extra-env=GOMEMLIMIT=2400MiB"
                # The metrics API is served by the metrics-server ArgoCD app
                # (enginarium); rke2's copy only cost a pod. Its helm uninstall
                # deletes APIService v1beta1.metrics.k8s.io (still annotated
                # with the rke2 release), and that app doesn't self-heal:
                # `argocd app sync metrics-server` right after the first
                # server runs this (not-yet-updated servers don't reinstall
                # the chart), and once more after the last.
                "--disable=rke2-metrics-server"
                # New in RKE2 1.37: a CronJob that every 8 hours sends SUSE the
                # cluster's version, node counts, CNI, ingress and OS (its
                # chart's NOTES.txt) and fetches CVE notices back: telemetry
                # we don't want. Disabled before the first 1.37 server starts,
                # it is never installed. (1.37's other new chart, rke2-gateway-api-crd,
                # stays: it takes over the Gateway API CRDs that
                # rke2-traefik-crd 42 no longer ships, and Traefik's
                # kubernetesGateway provider needs them.)
                "--disable=rke2-security-responder"
                # The API VIP and its name (HOM-232), so kubectl can verify the
                # apiserver whichever node holds it. Changing these rewrites
                # the rke2-server unit and regenerates the serving cert: one
                # server at a time, etcd 3/3 between. The domain is cartographa's
                # lan.domain, spelled out (modules/cartographa/_chart.nix).
                "--tls-san=${vip}"
                "--tls-san=k8s.omnissiah.internal"
                # Spegel, RKE2's embedded registry mirror, on every node
                # (rke2/rke2-registry-cache.nix, HOM-121). Changing it restarts
                # rke2-server: one server at a time.
                "--embedded-registry"
              ];

              tokenFile = config.clan.core.vars.generators.taghmata-node-token.files.node-token.path;

              openFirewall = true;
            }
            // optionalAttrs (!settings.founder) {
              serverAddr = joinAddressOf self roles;
            }
            // optionalAttrs (!worksToo) {
              nodeTaints = [ "node-role.kubernetes.io/control-plane=:NoSchedule" ];
            };

            # The Kubernetes API VIP (HOM-232): kubectl at
            # https://k8s.omnissiah.internal:6443 works with any control-plane
            # node up. VRRP over unicast between the fabricators; a node holds
            # the VIP only while its own kube-apiserver answers /readyz (two
            # failed checks, 2 s apart, give it up). All BACKUP at the same
            # priority with nopreempt: the VIP stays where it is until that
            # node fails, instead of moving back when another returns.
            # The VIP is a /32 on the node's LAN interface: Calico takes the
            # node address from the Kubernetes InternalIP, not the
            # interfaces, and MetalLB's pool is elsewhere (cartographa vips).
            # No VRRP authentication; as with MetalLB's ARP, anything on the
            # LAN could claim the address. Runbook: docs/manual.md "The
            # Kubernetes API VIP (HOM-232)".
            #
            # Not keepalived's openFirewall: it adds unguarded
            # `ip46tables -D nixos-fw -p vrrp|ah` stop commands, so the first
            # firewall reload after enabling it failed ("Bad rule") and left
            # the old ruleset in place (2026-12-20). VRRP is accepted from the
            # other fabricators only; nixos-fw is rebuilt on every reload, so
            # these need no stop commands.
            networking.firewall =
              if config.networking.nftables.enable then
                {
                  extraInputRules = concatMapStrings (peer: ''
                    ip saddr ${peer} ip protocol vrrp accept comment "keepalived k8s-api"
                  '') peers;
                }
              else
                {
                  extraCommands = concatMapStrings (peer: ''
                    iptables -w -A nixos-fw -p vrrp -s ${peer} -m comment --comment "keepalived k8s-api" -j nixos-fw-accept
                  '') peers;
                };
            services.keepalived = {
              enable = true;
              enableScriptSecurity = true;
              vrrpScripts.kube-apiserver = {
                script = "${apiserverReady}";
                user = "root";
                interval = 2;
                timeout = 3;
                fall = 2;
                rise = 2;
              };
              vrrpInstances.k8s-api = {
                interface = settings.apiVipInterface;
                state = "BACKUP";
                # Unique on the LAN: no other VRRP was seen there (2026-12-20).
                virtualRouterId = 50;
                priority = 100;
                noPreempt = true;
                unicastSrcIp = nodeIP;
                unicastPeers = peers;
                virtualIps = [ { addr = "${vip}/32"; } ];
                trackScripts = [ "kube-apiserver" ];
              };
            };
          };
      };
  };

  roles.skitarii = {
    description = "Takes workloads. An RKE2 agent, unless the machine is also a fabricator.";

    interface.options = { };

    perInstance =
      {
        machine,
        roles,
        ...
      }:
      let
        commands = holds roles "fabricator" machine;
      in
      {
        nixosModule =
          {
            config,
            lib,
            pkgs,
            self,
            ...
          }:
          {
            imports = optional (!commands) common;

            services.tailscale = {
              enable = lib.mkForce false;
            };

            swapDevices = [
              {
                size = 50 * 1024;
                device = "/mnt/storage/swapFile";
              }
            ];

            systemd.services.iscsid.serviceConfig = {
              PrivateMounts = "yes";
              BindPaths = "/run/current-system/sw/bin:/bin";
            };

            # Make mount helpers visible in FHS-ish locations Longhorn expects via nsenter
            systemd.tmpfiles.rules = [
              "d /mnt/storage/garage 0755 root root -"
              "d /var/lib/nfs 0755 root root -"
              "d /var/lib/nfs/sm 0755 root root -"
              "d /var/lib/nfs/sm.bak 0755 root root -"
              "L+ /bin/mount - - - - ${pkgs.util-linux}/bin/mount"
              "L+ /usr/bin/mount - - - - ${pkgs.util-linux}/bin/mount"

              # NFS helper name can vary by distro; these two paths cover common expectations
              "L+ /sbin/mount.nfs - - - - ${pkgs.nfs-utils}/bin/mount.nfs"
              "L+ /usr/sbin/mount.nfs - - - - ${pkgs.nfs-utils}/bin/mount.nfs"

              # iSCSI tools for Longhorn volume attachment
              "L+ /sbin/iscsiadm - - - - ${pkgs.openiscsi}/bin/iscsiadm"
              "L+ /usr/bin/iscsiadm - - - - ${pkgs.openiscsi}/bin/iscsiadm"

              # fstrim for Longhorn trimFilesystem action (nsenter uses this path)
              "L+ /usr/bin/fstrim - - - - ${pkgs.util-linux}/bin/fstrim"
            ];

            environment.systemPackages = with pkgs; [
              nfs-utils
              util-linux
              openiscsi
              cryptsetup
            ];
            boot.kernelModules = [
              "iscsi_tcp"
              "dm_crypt"
            ];

            services.rpcbind.enable = true;
            systemd.packages = [ pkgs.nfs-utils ];
            systemd.services.rpc-statd.wantedBy = [ "multi-user.target" ];

            services.openiscsi = {
              enable = true;
              name = "iqn.2005-10.org.open-iscsi:${config.networking.hostName}";
            };

            networking.interfaces.enp2s0.useDHCP = false;

            # Prevent NetworkManager from managing k8s node interfaces
            environment.etc."NetworkManager/conf.d/storage-network.conf".text = ''
              [keyfile]
              unmanaged-devices=interface-name:enp2s0;interface-name:enp1s0
            '';

            # No autoDeployCharts or manifests on an agent: charts and manifests
            # are applied by server nodes only.
            services.imperium.taghmata.rke2.agent = lib.mkIf (!commands) {
              enable = true;
              inherit clusterName;
              serverAddr = joinAddressOf self roles;
              tokenFile = config.clan.core.vars.generators.taghmata-node-token.files.node-token.path;
              # Pinned like the servers' (rke2/server.nix nodeIP): the machine's
              # address in modules/cartographa/_chart.nix, not whatever kubelet
              # picks among the CI slots' /32s and a second NIC.
              nodeIP = self.lib.hosts.${config.networking.hostName}.ip;
              nodeLabels = [
                "role=worker"
                "cluster=${clusterName}"
              ];
              openFirewall = true;
            };
          };
      };
  };
}
