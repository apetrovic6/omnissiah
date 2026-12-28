# The hAP's internet connection: PPPoE to HT over ether1, staged OFF until the
# HT box is in bridge mode (docs/manual.md "Cutover plan (HOM-95)").
#
# The interface is a member of WAN in ./firewall.nix, so the rules cover it from
# the start. `checks.<system>.tofunix-network` (./check-wan.jq) holds this file
# to its invariants.
{ lib, relic, ... }:
let
  # false until the cutover, and only after `lanActive` (./lan.nix), which turns
  # ether1's DHCP client off. The plan must then show exactly one change:
  # routeros_interface_pppoe_client.wan `disabled` true -> false.
  wanActive = false;

  # HT didn't know. Null dials directly on ether1: HT may want no tag, or the box
  # may add it in bridge mode. With an id, the client dials over a VLAN interface
  # on ether1. The cutover's scan decides: untagged, then 1203 (a forum's number
  # for HT's VDSL), then 100 (its fibre).
  vlanId = null;

  # UNCONFIRMED, HT didn't know: PPPoE's usual 1492 (1500 minus its 8-byte
  # header), which the forum gives too.
  mtu = "1492";

  useVlan = vlanId != null;
in
{
  reliquary.pppoe_secrets = {
    generator = "tofunix-pppoe-secret";
    # As for routeros_secrets (./conduits.nix): the flake builds before the
    # owner has generated the var. A plan needs it.
    sourceFile = "\${path.cwd}/vars/shared/tofunix-pppoe-secret/tofunix-pppoe-secret/value";
  };

  resource = {
    # The firewall check forbids mangle rules, so the MSS is clamped here.
    # Without it, sites whose path drops "fragmentation needed" hang.
    routeros_ppp_profile.wan = {
      name = "wan";
      change_tcp_mss = "yes";
      comment = "PPPoE to HT";
    };

    routeros_interface_pppoe_client.wan = {
      name = "pppoe-wan";
      interface = if useVlan then "\${routeros_interface_vlan.wan.name}" else "ether1";
      profile = "\${routeros_ppp_profile.wan.name}";
      user = relic "pppoe_secrets" "username";
      password = relic "pppoe_secrets" "password";
      add_default_route = true;
      # The router has no DNS servers of its own (./services.nix).
      use_peer_dns = true;
      max_mtu = mtu;
      max_mru = mtu;
      disabled = !wanActive;
      comment = "WAN, PPPoE to HT";
    };
  }
  // lib.optionalAttrs useVlan {
    # Always on, unlike the client, so it can be scanned for a PPPoE server
    # before `wanActive`. Without an address it carries nothing else.
    routeros_interface_vlan.wan = {
      name = "vlan-wan";
      interface = "ether1";
      vlan_id = vlanId;
      disabled = false;
      comment = "HT's PPPoE VLAN";
    };
  };
}
