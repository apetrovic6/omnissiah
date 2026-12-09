{ topology }:
let
  firewallUnit = "offsite-monitoring-firewall.service";
  provisioned = {
    assertion = topology.ready;
    message = "Off-site monitoring hosts are enabled: provision the Clan WireGuard network and key vars for every participant before building these hosts.";
  };
in
{
  _class = "clan.service";
  manifest.name = "offsite-monitoring";
  manifest.readme = "Pull node metrics from dedicated Clan WireGuard controller addresses.";

  roles.exporter = {
    description = "Export metrics only on this controller's overlay address.";
    perInstance.nixosModule =
      {
        self,
        config,
        lib,
        ...
      }:
      let
        host = config.networking.hostName;
      in
      {
        imports = [ self.nixosModules.node-exporter ];
        assertions = [ provisioned ];
        # Scrapes terminate on the controller; it does not route between peers.
        boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = lib.mkForce 0;
        services.imperium.nodeExporter = {
          port = topology.exporterPort;
          overlay = {
            inherit (topology) interface;
            address = topology.controllerAddress host;
            source = topology.peerAddress host;
          };
        };
      };
  };

  roles.gateway = {
    description = "Allow the cluster to pull off-site metrics without routing the LAN into the overlay.";
    perInstance.nixosModule =
      {
        self,
        lib,
        ...
      }:
      {
        imports = [
          self.nixosModules.offsite-scrape-proxy
          (import ../modules/rites/_offsite-firewall.nix { inherit (topology) interface; })
        ];
        assertions = [ provisioned ];
        # Reserve UDP 51820 for Newt; no firewall opening for this peer port.
        networking.wireguard.interfaces.${topology.interface}.listenPort = topology.gatewayPort;
        services.imperium.offsiteScrapeProxy = {
          enable = true;
          listenAddress = topology.gatewayAddress;
          port = topology.proxyPort;
          inherit (topology) scrapeSources;
          targets = lib.mapAttrs (host: _: topology.target host) topology.controllers;
        };
        systemd.services.offsite-scrape-proxy = {
          bindsTo = [ firewallUnit ];
          after = [ firewallUnit ];
          wantedBy = lib.mkForce [ firewallUnit ];
        };
      };
  };
}
