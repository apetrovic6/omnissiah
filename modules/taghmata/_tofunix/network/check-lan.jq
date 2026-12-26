# The invariants of ./lan.nix and ./dhcp.nix, checked on the generated
# configuration by `checks.<system>.tofunix-network` (networkCheck in
# ../../tofunix.nix), with `--arg gateway <lan.gateway>/<prefix>`. Prints one
# line per violation. `disabled` must be a plain boolean everywhere: a missing
# one counts as enabled on the router.

def merged($type): (.resource[$type] // []) | add // {};

merged("routeros_ip_address") as $addresses
| merged("routeros_ip_dhcp_client") as $clients
| merged("routeros_ip_dhcp_server") as $servers
| ([$addresses[] | select(.disabled != true)] != []) as $lanOn
| ([$clients[] | select(.disabled != true)] != []) as $clientOn
| ([$servers[] | select(.disabled != true)] != []) as $serverOn
| [
    # 1. One LAN address, cartographa's, on bridge.
    (if ($addresses | keys) != ["lan"]
     then "routeros_ip_address is \($addresses | keys), want only lan" else empty end),
    ($addresses.lan // {}
     | if .address != $gateway or .interface != "bridge"
       then "routeros_ip_address.lan is \(.address) on \(.interface), want \($gateway) on bridge"
       else empty end),

    # 2. The one DHCP client is ether1's.
    (if ($clients | keys) != ["ether1"] or $clients.ether1.interface != "ether1"
     then "routeros_ip_dhcp_client is not exactly one client, on ether1" else empty end),

    # 3. Every switch is a boolean, never unset or a reference.
    ({routeros_ip_address: $addresses, routeros_ip_dhcp_client: $clients, routeros_ip_dhcp_server: $servers}
     | to_entries[] | .key as $type | .value | to_entries[]
     | select(.value.disabled | type != "boolean")
     | "\($type).\(.key).disabled is not a boolean"),

    # 4. Never 192.168.1.0/24 on both sides: ether1's lease comes from the HT
    #    box, in the LAN's own range. The client goes off before the address
    #    comes on.
    (if $lanOn and $clientOn
     then "the LAN address is enabled while the DHCP client on ether1 is: the same range on both sides" else empty end),
    (if ($addresses.lan.depends_on // []) | index("routeros_ip_dhcp_client.ether1") | not
     then "routeros_ip_address.lan does not depend_on routeros_ip_dhcp_client.ether1" else empty end),

    # 5. A DHCP server without the LAN address hands out a gateway that is not
    #    there, or is the HT box.
    (if $serverOn and ($lanOn | not)
     then "the LAN DHCP server is enabled while the LAN address is not" else empty end)
  ]
| .[]
