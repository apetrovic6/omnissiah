# The hAP's address on the LAN, `lan.gateway` from cartographa, staged OFF
# until the cutover (docs/manual.md "Cutover plan (HOM-95)"), and defconf's
# DHCP client on ether1, which must be off whenever that address is on.
#
# Until the cutover the HT box is 192.168.1.1 and leases ether1 an address in
# the same 192.168.1.0/24. With the LAN address on as well, that range would be
# on both sides of the router. `checks.<system>.tofunix-network`
# (./check-lan.jq) refuses that combination, and LAN DHCP without the address.
#
# The staging address, 192.168.88.1/24, is not here: tofu connects through it,
# and it is removed by hand after the cutover.
{ lib, lan, ... }:
let
  # false until the cutover. Turn it on or off only while nothing is plugged
  # into ether1. The plan must show exactly two changes: `disabled` on
  # routeros_ip_dhcp_client.ether1 and, the other way, on
  # routeros_ip_address.lan.
  lanActive = false;

  prefixLength = lib.last (lib.splitString "/" lan.cidr);
in
{
  # Exists since defconf. Should `interface=` fail at plan time, use the `*N`
  # id from `:put [/ip/dhcp-client get [print show-ids]]`.
  importBlocks = [
    {
      to = "routeros_ip_dhcp_client.ether1";
      id = "interface=ether1";
    }
  ];

  resource = {
    # The router's current values, defconf's comment included, so that adopting
    # it changes nothing and the lease stays.
    routeros_ip_dhcp_client.ether1 = {
      interface = "ether1";
      add_default_route = "yes";
      use_peer_dns = true;
      use_peer_ntp = true;
      comment = "defconf";
      disabled = lanActive;
    };

    routeros_ip_address.lan = {
      address = "${lan.gateway}/${prefixLength}";
      interface = "bridge";
      disabled = !lanActive;
      comment = "LAN, cartographa lan.gateway";
      # Turning on: the client goes off first. tofu does not reverse this when
      # turning off, one reason ether1 stays unplugged for that apply too.
      depends_on = [ "routeros_ip_dhcp_client.ether1" ];
    };
  };
}
