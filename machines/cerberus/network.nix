# Addressing and DNS.
{
  self,
  lib,
  config,
  ...
}:
{
  # A static address through networkd, and no NetworkManager. modules/stc/_base.nix
  # enables NetworkManager and the hardware config enables DHCP on ens18 in
  # networkd, so this host ran two DHCP clients on one NIC: NetworkManager got
  # .105, networkd .163, and both pushed the router's DNS onto the link. This
  # host is the LAN's DNS server, so it should not depend on DHCP at all. Keep
  # .105 reserved on the router for its MAC (cartographa `hosts.cerberus.mac`).
  networking.networkmanager.enable = lib.mkForce false;

  networking.interfaces.ens18 = {
    useDHCP = lib.mkForce false;
    ipv4.addresses = [
      {
        address = self.lib.hosts.cerberus.ip;
        prefixLength = 24;
      }
    ];
  };

  networking.defaultGateway = {
    address = self.lib.lan.gateway;
    interface = "ens18";
  };

  # Only the LAN's Blocky resolvers (this host is one of them), as on the
  # workstations (modules/stc/_workstation.nix). The router and 9.9.9.9 both give the public answer
  # for the split-horizon names: ncps.noosphere.uk resolved to the VPS, which
  # served Traefik's default certificate, and CI substitution from ncps failed.
  networking.nameservers = self.lib.lan.resolvers;

  services.resolved.settings.Resolve.FallbackDNS = [ ];
}
