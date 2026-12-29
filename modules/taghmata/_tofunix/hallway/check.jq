# The invariants of the hallway repeater, checked on the generated
# configuration by `checks.<system>.tofunix-hallway` (hallwayCheck in
# ../../tofunix.nix). Prints one line per violation.

def merged($type): (.resource[$type] // []) | add // {};
def fromVar: type == "string" and test("^\\$\\{data\\.sops_file\\.[^}]+\\}$");

merged("routeros_wifi") as $radios
| merged("routeros_ip_address") as $addresses
| merged("routeros_ip_service") as $services
| .provider as $provider
| [
    # 1. It never answers DHCP, and never takes an uplink on a cable: the
    #    router is the LAN's only DHCP server.
    ((.resource | keys[]) | select(test("^routeros_(ip_dhcp|ip_pool|ip_firewall_nat|interface_pppoe)"))
     | "\(.) is declared, but the repeater only bridges"),

    # 2. One uplink, a station; nothing broadcasts.
    (if ($radios | keys) != ["wifi1", "wifi2"]
     then "routeros_wifi is \($radios | keys), want wifi1 and wifi2" else empty end),
    (if $radios.wifi1.configuration.mode != "station-bridge"
     then "wifi1 is not station-bridge" else empty end),
    (if ($radios.wifi1.disabled | type) != "boolean"
     then "routeros_wifi.wifi1.disabled is not a boolean" else empty end),
    (if $radios.wifi2.disabled != true
     then "wifi2 is on, with no network declared for it" else empty end),

    # 3. Its one LAN address is cartographa's, never the router's.
    (if [$addresses[] | .address] != [$address] or $addresses.lan.interface != "bridge"
     then "the LAN address is \([$addresses[] | .address]), want only \($address), on bridge" else empty end),

    # 4. Nothing secret is typed in: this repository is public.
    (if [$radios.wifi1.configuration.ssid, $radios.wifi1.security.passphrase,
         ($provider | .. | objects | select(has("hosturl")) | .password)]
        | length == 3 and all(fromVar) | not
     then "the Wi-Fi name, its passphrase or the login is not read from a var" else empty end),

    # 5. Management is encrypted.
    ("www", "telnet", "ftp", "api", "api_ssl"
     | select($services[.].disabled != true) | "the service \(.) is not off")
  ]
| .[]
