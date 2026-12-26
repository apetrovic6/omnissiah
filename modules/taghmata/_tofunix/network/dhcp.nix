# The hAP's LAN DHCP, from cartographa (modules/cartographa/_chart.nix `lan`,
# and `dhcpLeases`: every host with a `mac`), staged DISABLED until the
# cutover (docs/manual.md "MikroTik routers"). Nothing here is typed by hand:
# give a host its `mac` in the chart and it gets a reservation.
#
# The server is the only one on lanInterface: defconf's `dhcp1`, its
# `default-dhcp` pool and its 192.168.88.0/24 network are removed by hand
# before the first plan with this file. While staging, the bridge still has
# 192.168.88.1/24, so the 192.168.1.0/24 pool, network and leases behind a
# disabled server answer nobody.
#
# Lease time, `authoritative`, `add-arp` and conflict detection are RouterOS's
# defaults; set them on routeros_ip_dhcp_server.lan if ever needed. MACs are
# lowercase in the chart; the provider compares them case-insensitively.
# `checks.<system>.tofunix-network` (networkCheck in ../../tofunix.nix) holds
# the generated configuration to cartographa.
{
  lib,
  lan,
  dhcpLeases,
  ...
}:
let
  # false until the cutover. The ISP router's DHCP server on the same LAN
  # can't be turned off, and two live servers would hand out conflicting
  # leases. Flip this to true only once the hAP is the LAN's gateway
  # (`lanActive` in ./lan.nix, applied) and the HT box is off the LAN; the
  # check refuses it before. The plan must then show exactly one change:
  # routeros_ip_dhcp_server.lan `disabled` true -> false.
  dhcpActive = false;

  # defconf's bridge, which carries the LAN at the cutover (VLANs come later,
  # HOM-82).
  lanInterface = "bridge";

  prefixLength = lib.toInt (lib.last (lib.splitString "/" lan.cidr));
in
{
  resource = {
    routeros_ip_pool.lan = {
      name = "lan";
      ranges = [ lan.dhcp.pool ];
      comment = "LAN pool, cartographa lan.dhcp.pool";
    };

    # Clients find their network by address; it names no server.
    routeros_ip_dhcp_server_network.lan = {
      address = lan.cidr;
      inherit (lan) gateway domain;
      netmask = prefixLength;
      # The Blocky resolvers, not the router: only they know the
      # split-horizon names.
      dns_server = lan.resolvers;
      comment = "LAN, cartographa lan";
    };

    # Renaming it forces a replace (provider 1.99.1), so the name stays.
    routeros_ip_dhcp_server.lan = {
      name = "lan";
      interface = lanInterface;
      address_pool = "\${routeros_ip_pool.lan.name}";
      disabled = !dhcpActive;
      # RouterOS's default, spelled out: unset, the provider tries to clear it
      # and the router refuses ("at least one dynamic lease identifier").
      dynamic_lease_identifiers = "client-mac,client-id";
      comment = "LAN DHCP, staged disabled until the cutover (docs/manual.md \"MikroTik routers\")";
    };

    # Keyed by host, so a renumber or a new MAC is an in-place update. A
    # static lease on a disabled server is never offered, so the leases need
    # no switch of their own.
    routeros_ip_dhcp_server_lease = lib.listToAttrs (
      map (lease: {
        inherit (lease) name;
        value = {
          address = lease.ip;
          mac_address = lease.mac;
          server = "\${routeros_ip_dhcp_server.lan.name}";
          comment = "${lease.name} (cartographa)";
        };
      }) dhcpLeases
    );
  };
}
