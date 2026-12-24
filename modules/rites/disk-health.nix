# SMART disk health on the bare-metal hosts (HOM-70): smartd, and the smartctl
# exporter for the cluster's VictoriaMetrics. docs/manual.md "Disk health
# (SMART, HOM-70)".
#
# Imported by the `base` role; on only where modules/cartographa/_disks.nix
# lists disks for the host (terra, luna, sol, titan). The same list drives the
# `smartctl` scrape and the `vm-disk-health` rules in victoria-metrics, so a
# disk added there is both read here and expected there.
#
# smartd: explicit devices, no DEVICESCAN (it would pick up the USB sticks), and
# every notification off. Alerting is VictoriaMetrics' job; smartd's findings
# only go to the journal.
#
# Exporter (smartctl_exporter 0.15.0): with explicit devices it never rescans.
# A device that never reads successfully emits no series (the
# SmartDeviceUnreadable rule compares `smartctl_devices` with the status series);
# one that fails after a good read keeps serving its last good JSON from cache,
# so a disk that drops off the bus later is not seen by the exporter.
#
# Who may scrape: the same node IPs as node_exporter (modules/rites/node-exporter.nix),
# where the reasoning is: a scrape to another host leaves the vmagent pod's node
# masqueraded to that node's IP. A scrape to the pod's own node arrives from the
# pod IP instead; Calico accepts that before the NixOS firewall
# (FELIX_DEFAULTENDPOINTTOHOSTACTION=ACCEPT on calico-node), as for etcd's
# LAN-only :2381.
{ self, ... }: {
  flake.nixosModules.disk-health =
    { config, lib, ... }:
    let
      inherit (lib)
        mkIf
        mkOption
        types
        concatMapStringsSep
        concatStringsSep
        mapAttrsToList
        ;
      cfg = config.services.imperium.diskHealth;
      facterDisks = config.hardware.facter.report.hardware.disk or [ ];
      facterNames = lib.concatMap (disk: disk.unix_device_names or [ ]) facterDisks;
      unknown = builtins.filter (device: !(builtins.elem device facterNames)) cfg.devices;
    in
    {
      options.services.imperium.diskHealth = {
        devices = mkOption {
          type = types.listOf (types.strMatching "/dev/disk/by-id/[^/]+");
          default = self.lib.disks.${config.networking.hostName} or [ ];
          defaultText = "modules/cartographa/_disks.nix for this host, or [ ]";
          description = "The disks smartd and the smartctl exporter read, as /dev/disk/by-id paths.";
        };
        enable = mkOption {
          type = types.bool;
          default = cfg.devices != [ ];
          defaultText = "true when `devices` is not empty";
        };
        port = mkOption {
          type = types.port;
          default = 9633;
        };
        scrapeSources = mkOption {
          type = types.attrsOf types.str;
          default = config.services.imperium.nodeExporter.scrapeSources;
          defaultText = "services.imperium.nodeExporter.scrapeSources";
          description = "name -> IPv4 address allowed to scrape: the cluster nodes.";
        };
      };

      config = mkIf cfg.enable {
        assertions = [
          {
            # A typo or a replaced disk fails here, not as a silent missing
            # series. Skipped when the host has no facter report.
            assertion = facterDisks == [ ] || unknown == [ ];
            message = "disk-health: ${concatStringsSep ", " unknown} not in this host's facter.json; update modules/cartographa/_disks.nix (or re-capture facter.json)";
          }
        ];

        services.smartd = {
          enable = true;
          autodetect = false;
          devices = map (device: { inherit device; }) cfg.devices;
          notifications = {
            mail.enable = false;
            wall.enable = false;
            x11.enable = false;
            systembus-notify.enable = false;
          };
        };

        services.prometheus.exporters.smartctl = {
          enable = true;
          inherit (cfg) port devices;
          listenAddress = "0.0.0.0";
          # Would open the port to everyone; the rules below are per source.
          openFirewall = false;
        };

        # One rule per source, in whichever backend the host uses (as
        # node-exporter.nix). iptables: plain `iptables`, since an IPv4 source
        # is a parse error for ip6tables.
        networking.firewall = mkIf config.networking.firewall.enable (
          if config.networking.nftables.enable then
            {
              extraInputRules = ''
                ip saddr { ${concatStringsSep ", " (builtins.attrValues cfg.scrapeSources)} } tcp dport ${toString cfg.port} accept comment "prometheus-smartctl-exporter"
              '';
            }
          else
            {
              extraCommands = concatMapStringsSep "\n" (
                { name, ip }:
                ''
                  iptables -w -A nixos-fw -p tcp --dport ${toString cfg.port} -s ${ip}/32 -m comment --comment prometheus-smartctl-exporter:${name} -j nixos-fw-accept
                ''
              ) (mapAttrsToList (name: ip: { inherit name ip; }) cfg.scrapeSources);
            }
        );
      };
    };
}
