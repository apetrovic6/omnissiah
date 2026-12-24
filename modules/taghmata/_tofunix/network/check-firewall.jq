# The firewall invariants of ./firewall.nix and ./services.nix, checked on the
# generated configuration by `checks.<system>.tofunix-network`
# (networkCheck in ../../tofunix.nix). Prints one line per violation; no
# output means the configuration holds them. docs/manual.md "Firewall and NAT
# (HOM-95)" explains each.

# Resources are lists of one-key objects; `add` merges them.
def merged($type): (.resource[$type] // []) | add // {};
def listRef($name): "${routeros_interface_list.\($name).name}";
def isDrop: .action == "drop" or .action == "reject" or .action == "tarpit";
def notLan: listRef("lan") as $lan | "!" + $lan;
# A drop that can never match valid traffic arriving on LAN.
def spares_lan: .connection_state == "invalid"
  or .in_interface_list == notLan
  or .in_interface_list == listRef("wan");
def isEstablishedAccept: .action == "accept"
  and ((.connection_state // "") | split(",") | index("established") and index("related"));
# Attributes beyond these would narrow a rule the invariants rely on
# (`disabled = true` is refused on its own, invariant 4).
def extraKeys($allowed): keys - $allowed - ["chain", "action", "comment", "depends_on", "disabled"];
def establishedKeys: ["connection_state"];

merged("routeros_ip_firewall_filter") as $rules
| (merged("routeros_move_items").filter.sequence // []) as $sequence
| "^\\$\\{routeros_ip_firewall_filter\\.(?<key>[A-Za-z0-9_-]+)\\.id\\}$" as $idRef
| ($sequence | map(if test($idRef) then capture($idRef).key else "<\(.)>" end)) as $order
| [$order[] | select($rules[.].chain == "input")] as $input
| [$order[] | select($rules[.].chain == "forward")] as $forward
| [
    # 1. The pinned order holds every rule, once, and nothing else.
    (if ($rules | length) == 0 then "no filter rules are declared" else empty end),
    (if ($order | sort) != ($rules | keys) or ($order | length) != ($order | unique | length)
     then "routeros_move_items.filter.sequence \($order) is not every filter rule \($rules | keys) exactly once"
     else empty end),

    # 2. Each rule depends on the one before it, so the first apply creates
    #    them in the pinned order.
    ($order | to_entries[] | .key as $i | .value as $key
     | ($rules[$key].depends_on // null) as $deps
     | (if $i == 0 then null else ["routeros_ip_firewall_filter.\($order[$i - 1])"] end) as $want
     | if $deps != $want
       then "filter rule \($key) depends_on \($deps), want \($want)"
       else empty end),

    # 3. No drop (drop, reject, tarpit) can match valid traffic that comes in
    #    on LAN, and no other table can drop or untrack it before the filter.
    ($rules | to_entries[] | select(.value | isDrop) | select(.value | spares_lan | not)
     | "filter rule \(.key) drops traffic from LAN: a drop must match connection_state invalid or in_interface_list !LAN or WAN"),
    (("routeros_ip_firewall_raw", "routeros_ip_firewall_mangle") as $table
     | merged($table) | keys[]
     | "\($table).\(.) is declared: raw and mangle rules are not checked, so none may exist"),

    # 4. No rule is switched off: a disabled accept is a lockout waiting for
    #    a stricter drop, a disabled drop is a hole, a disabled masquerade
    #    cuts the LAN (and tofu's state traffic) off.
    ($rules | to_entries[] | select(.value.disabled == true)
     | "filter rule \(.key) is disabled: remove it instead"),
    (merged("routeros_ip_firewall_nat") | to_entries[] | select(.value.disabled == true)
     | "NAT rule \(.key) is disabled: remove it instead"),

    # 5. Input: accept established first; the management accept from LAN
    #    exists, covers SSH, www-ssl and WinBox and nothing narrower, and only
    #    `invalid` drops precede it.
    (if ($input | length) == 0 or ($rules[$input[0]] | isEstablishedAccept | not)
     then "the first input rule is not accept established,related"
     elif ($rules[$input[0]] | extraKeys(establishedKeys)) != []
     then "input rule \($input[0]) (accept established) has extra matchers \($rules[$input[0]] | extraKeys(establishedKeys))"
     else empty end),
    (($input | index("input_management")) as $mgmt
     | if $mgmt == null then "input_management is missing from the input chain"
       else
         ($rules.input_management
          | if .action != "accept" or .protocol != "tcp" or .in_interface_list != listRef("lan")
              or (((.dst_port // "") | split(",")) as $ports | ["22", "443", "8291"] | all(. as $p | $ports | index($p)) | not)
            then "input_management must accept tcp 22,443,8291 from the LAN list"
            else empty end,
            (extraKeys(["protocol", "dst_port", "in_interface_list"]) as $extra
             | if $extra != [] then "input_management has extra matchers \($extra)" else empty end)),
         ($input[0:$mgmt][] | select($rules[.] | isDrop and .connection_state != "invalid")
          | "input drop \(.) precedes input_management")
       end),

    # 6. Forward: an accept established,related precedes every drop but
    #    `invalid`, or the replies from WAN (the LAN's, tofu's state traffic)
    #    are dropped.
    (($forward | map($rules[.] | isEstablishedAccept) | index(true)) as $est
     | if $est == null then "the forward chain has no accept established,related"
       else
         (if ($rules[$forward[$est]] | extraKeys(establishedKeys)) != []
          then "forward rule \($forward[$est]) (accept established) has extra matchers \($rules[$forward[$est]] | extraKeys(establishedKeys))"
          else empty end),
         ($forward[0:$est][] | select($rules[.] | isDrop and .connection_state != "invalid")
          | "forward drop \(.) precedes the established accept \($forward[$est])")
       end),

    # 7. NAT: masquerade out to WAN, nothing else (no dst-nat, no port
    #    forwards, no hairpin, no LAN-to-LAN masquerade).
    (merged("routeros_ip_firewall_nat") | to_entries[]
     | select(.value | .chain != "srcnat" or .action != "masquerade" or .out_interface_list != listRef("wan"))
     | "NAT rule \(.key) is not srcnat masquerade out_interface_list WAN"),

    # 8. bridge is an enabled member of LAN (until HOM-82). An in-place edit
    #    of the member is not caught by prevent_destroy, and without it every
    #    !LAN drop, MAC WinBox and neighbor discovery lose the LAN.
    (if [merged("routeros_interface_list_member")[]
         | select(.list == listRef("lan") and .interface == "bridge" and .disabled != true)] == []
     then "no enabled routeros_interface_list_member puts bridge in the LAN list"
     else empty end),

    # 9. The management services stay on, unrestricted, on the ports
    #    input_management accepts: tofu's REST (www-ssl), SSH and WinBox.
    (merged("routeros_ip_service") as $services
     | {www_ssl: ["www-ssl", 443], ssh: ["ssh", 22], winbox: ["winbox", 8291]}
     | to_entries[] | .key as $key | .value[0] as $name | .value[1] as $port
     | $services[$key]
     | if . == null or .numbers != $name or .disabled != false or .address != "" or .port != $port
       then "routeros_ip_service.\($key) must be \($name), disabled = false, address = \"\", port = \($port)"
       else empty end),

    # 10. The settings the ruleset relies on.
    (if (merged("routeros_ip_dns").hap.allow_remote_requests) != false
     then "routeros_ip_dns.hap.allow_remote_requests is not false" else empty end),
    (if (merged("routeros_ipv6_settings").hap.disable_ipv6) != true
     then "routeros_ipv6_settings.hap.disable_ipv6 is not true: IPv6 has no firewall" else empty end),
    (if (merged("routeros_ip_upnp").hap.enabled) != false
     then "routeros_ip_upnp.hap.enabled is not false" else empty end),
    (if (merged("routeros_tool_mac_server_winbox").hap.allowed_interface_list) != listRef("lan")
     then "MAC WinBox (the fallback) is not on the LAN list" else empty end)
  ]
| .[]
