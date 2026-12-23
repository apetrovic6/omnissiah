# node_exporter outside the cluster, scraped by Prometheus. The `base` role
# enables LAN pulls; the `offsite` role binds to a dedicated WireGuard address.
# Both are selected by inventory/machines.nix (prometheus-stack/nodes.nix).
#
# Off on the RKE2 nodes: the cluster's own node-exporter DaemonSet already runs
# there, on the same port.
#
# Generalized from cerberus's (2026-11), whose reasoning holds for every host:
#
# Who may scrape. Prometheus runs in the cluster, so its scrape leaves through
# whichever node the pod is on and arrives masqueraded to that node's IP (there
# is no route for the pod CIDR). Hence all four node IPs, and nothing wider:
# no LAN range, so no other device can read a host's metrics.
#
# Collector flags (node_exporter 1.12.1, from its own --help):
# - The exclusion flags REPLACE the defaults, so each value below is the
#   default plus our entries, not a short list that would re-enable every
#   pseudo-filesystem.
# - `$$` is not a typo: the module splices these into ExecStart, where systemd
#   expands `$VAR`; `$$` reaches the exporter as the `$` the regex needs.
# - /mnt and nfs/nfs4/cifs/smb are excluded: statfs() on a dead NAS mount would
#   stall the scrape, and NAS health is not this exporter's job.
# - The systemd collector is on (off by default): a failed unit is the most
#   useful signal on these hosts. Unit filter keeps .mount units, since a
#   failed NAS mount is the first hard sign the NAS link is broken.
# - The textfile collector reads `*.prom` files from `textfileDirectory`: how a
#   timer-driven job (the borg backups, modules/rites/_borgbackup-client.nix)
#   reports when it last succeeded. A writer replaces its file atomically
#   (write a temporary name, then rename) so a scrape never sees half a file.
#   Keep it on local disk: a file on NFS could stall the scrape like statfs().
{ self, ... }: {
  flake.nixosModules.node-exporter =
    {
      config,
      lib,
      utils,
      ...
    }:
    let
      inherit (lib)
        mkIf
        mkOption
        types
        concatMapStringsSep
        concatStringsSep
        mapAttrsToList
        mkMerge
        ;
      cfg = config.services.imperium.nodeExporter;
      inherit (cfg) overlay;
      overlayDevice = "${utils.escapeSystemdPath "/sys/subsystem/net/devices/${overlay.interface}"}.device";
      overlayFirewall = "offsite-monitoring-firewall.service";
    in
    {
      imports = [
        (import ./_offsite-firewall.nix {
          enable = cfg.enable && overlay != null;
          inherit (overlay) interface;
          exporter = {
            inherit (overlay) address source;
            inherit (cfg) port;
          };
        })
      ];

      options.services.imperium.nodeExporter = {
        enable = mkOption {
          type = types.bool;
          default = !(config.services.rke2.enable or false);
          defaultText = "true, except on RKE2 nodes";
        };
        port = mkOption {
          type = types.port;
          default = 9100;
        };
        textfileDirectory = mkOption {
          type = types.str;
          default = "/var/lib/node-exporter-textfile";
          description = ''
            Directory the textfile collector reads `*.prom` files from. Created
            root-owned and world-readable; writers run as root. On a machine with
            an ephemeral root, persist it, or a reboot drops the last-success
            timestamps until each job runs again.
          '';
        };
        scrapeSources = mkOption {
          type = types.attrsOf types.str;
          default = lib.mapAttrs (_: host: host.ip) {
            inherit (self.lib.hosts)
              luna
              terra
              sol
              mars
              lucius
              ;
          };
          description = "name -> IPv4 address allowed to scrape: the cluster nodes.";
        };
        overlay = mkOption {
          type = types.nullOr (
            types.submodule {
              options = {
                interface = mkOption { type = types.strMatching "[a-zA-Z0-9_.-]{1,15}"; };
                address = mkOption { type = types.strMatching "[0-9a-fA-F:]+"; };
                source = mkOption { type = types.strMatching "[0-9a-fA-F:]+"; };
              };
            }
          );
          default = null;
          description = "Bind to this WireGuard IPv6 address and admit only the named peer address.";
        };
      };

      config = mkMerge [
        (mkIf cfg.enable {
          systemd.tmpfiles.rules = [ "d ${cfg.textfileDirectory} 0755 root root -" ];

          services.prometheus.exporters.node = {
            enable = true;
            inherit (cfg) port;
            listenAddress = if overlay == null then "0.0.0.0" else "[${overlay.address}]";
            # Would open the port to everyone; the rules below are per source.
            openFirewall = false;
            enabledCollectors = [
              "systemd"
              "textfile"
            ];
            extraFlags = [
              "--collector.textfile.directory=${cfg.textfileDirectory}"
              "--collector.filesystem.mount-points-exclude=^/(dev|mnt|proc|run/credentials/.+|sys|var/lib/docker/.+|var/lib/containers/storage/.+)($$|/)"
              "--collector.filesystem.fs-types-exclude=^(autofs|binfmt_misc|bpf|cgroup2?|cifs|cifsdfs|configfs|debugfs|devpts|devtmpfs|fusectl|hugetlbfs|iso9660|mqueue|nsfs|nfs|nfs4|overlay|proc|procfs|pstore|rpc_pipefs|securityfs|selinuxfs|smb2|smb3|squashfs|erofs|sysfs|tracefs)$$"
              "--collector.systemd.unit-exclude=.+[.](automount|device|scope|slice)"
            ];
          };

          # One rule per source, in whichever backend the host uses. iptables:
          # plain `iptables`, since an IPv4 source is a parse error for ip6tables.
          networking.firewall = mkIf (overlay == null && config.networking.firewall.enable) (
            if config.networking.nftables.enable then
              {
                extraInputRules = ''
                  ip saddr { ${concatStringsSep ", " (builtins.attrValues cfg.scrapeSources)} } tcp dport ${toString cfg.port} accept comment "prometheus-node-exporter"
                '';
              }
            else
              {
                extraCommands = concatMapStringsSep "\n" (
                  {
                    name,
                    ip,
                  }:
                  ''
                    iptables -w -A nixos-fw -p tcp --dport ${toString cfg.port} -s ${ip}/32 -m comment --comment prometheus-node-exporter:${name} -j nixos-fw-accept
                  ''
                ) (mapAttrsToList (name: ip: { inherit name ip; }) cfg.scrapeSources);
              }
          );
        })
        (mkIf (cfg.enable && overlay != null) {
          systemd.services.prometheus-node-exporter = {
            after = [
              overlayDevice
              overlayFirewall
            ];
            bindsTo = [
              overlayDevice
              overlayFirewall
            ];
            partOf = [ overlayFirewall ];
            wantedBy = lib.mkForce [ overlayFirewall ];
            # The device can appear before networkd assigns its address.
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig.RestartSec = "1s";
          };
        })
      ];
    };
}
