# The invariants of ./wan.nix, checked on the generated configuration by
# `checks.<system>.tofunix-network` (networkCheck in ../../tofunix.nix). Prints
# one line per violation.

def merged($type): (.resource[$type] // []) | add // {};
def fromVar($key): . == "${data.sops_file.pppoe_secrets.data[\"\($key)\"]}";

merged("routeros_interface_pppoe_client") as $clients
| merged("routeros_interface_vlan") as $vlans
| merged("routeros_ppp_profile") as $profiles
| merged("routeros_ip_address") as $addresses
| merged("routeros_interface_list_member") as $members
| ($clients.wan // {}) as $wan
| [
    (if ($clients | keys) != ["wan"]
     then "routeros_interface_pppoe_client is \($clients | keys), want only wan" else empty end),

    # 1. The switch is a boolean, and WAN follows LAN: `lanActive` is what
    #    turns ether1's DHCP client off.
    (if ($wan.disabled | type) != "boolean"
     then "routeros_interface_pppoe_client.wan.disabled is not a boolean" else empty end),
    (if $wan.disabled != true and $addresses.lan.disabled != false
     then "the PPPoE client is enabled while the LAN address is not" else empty end),

    # 2. It is the internet connection: default route, DNS, clamped MSS.
    (if $wan.add_default_route != true
     then "the PPPoE client does not set the default route" else empty end),
    (if $wan.use_peer_dns != true
     then "the PPPoE client does not take the peer's DNS: the router has no other" else empty end),
    (if $wan.profile != "${routeros_ppp_profile.wan.name}" or $profiles.wan.change_tcp_mss != "yes"
     then "the PPPoE client's profile does not clamp the TCP MSS" else empty end),

    # 3. The firewall sees it as WAN. Off the list it is still dropped (the
    #    drops are !LAN), but nothing is masqueraded or logged.
    (if [$members[] | select(.list == "${routeros_interface_list.wan.name}"
           and .interface == "${routeros_interface_pppoe_client.wan.name}" and .disabled != true)] == []
     then "the PPPoE interface is not an enabled member of WAN" else empty end),

    # 4. The login is never typed in: this repository is public.
    (if ($wan.user | fromVar("username") | not) or ($wan.password | fromVar("password") | not)
     then "the PPPoE login is not read from the var" else empty end),

    # 5. It dials on ether1, or on the one VLAN there, which stays enabled for
    #    the cutover's scan.
    (if $vlans == {} then
       (if $wan.interface != "ether1" then "the PPPoE client dials on \($wan.interface), want ether1" else empty end)
     elif ($vlans | keys) != ["wan"] or $vlans.wan.interface != "ether1" or $vlans.wan.disabled != false
     then "routeros_interface_vlan is not exactly one enabled VLAN, on ether1"
     elif $wan.interface != "${routeros_interface_vlan.wan.name}"
     then "a WAN VLAN is declared, but the PPPoE client dials on \($wan.interface)"
     else empty end)
  ]
| .[]
