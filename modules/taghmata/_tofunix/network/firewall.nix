# The hAP's IPv4 firewall and NAT: a clean, declared ruleset in place of
# defconf's, which is removed by hand first (docs/manual.md "Firewall and NAT
# (HOM-95)"). IPv6 is off (./services.nix), so there is no IPv6 ruleset.
#
# Every rule names defconf's WAN and LAN interface lists, adopted below, never
# a port: the PPPoE cutover and the VLANs (HOM-82) change the lists' members,
# not the rules.
#
# Safety, because RouterOS Safe Mode does not cover REST:
# - Every drop matches only `connection-state=invalid` or traffic that did not
#   come in on LAN. Nothing valid that arrives on LAN is dropped, in any order
#   or in any partial apply: neither tofu's REST session from the workstation
#   nor its state traffic through the router.
# - The rules come from one ordered list. Each depends on the one before, so
#   tofu creates them one at a time, each appended at the end: the first apply
#   builds the table in order, `accept established` before any drop.
#   routeros_move_items then pins the order. A rule added later is appended
#   after the final drops, where it is inert, until the move places it.
# - Rules are keyed by purpose, never by position: re-keying would destroy and
#   recreate rules, `forward_established` included, in the middle of an apply.
# `checks.<system>.tofunix-network` (./check-firewall.jq) holds all of this.
{ lib, ... }:
let
  lanList = "\${routeros_interface_list.lan.name}";
  wanList = "\${routeros_interface_list.wan.name}";
  notLan = "!${lanList}";

  # In order. Defconf's shape, minus its IPsec and dst-nat rules (no IPsec,
  # no port forwards), plus the management accept and the WAN log.
  filterRules = [
    {
      key = "input_established";
      chain = "input";
      action = "accept";
      connection_state = "established,related,untracked";
      comment = "input: accept established, related, untracked";
    }
    {
      key = "input_invalid";
      chain = "input";
      action = "drop";
      connection_state = "invalid";
      comment = "input: drop invalid";
    }
    {
      key = "input_icmp";
      chain = "input";
      action = "accept";
      protocol = "icmp";
      comment = "input: accept ICMP";
    }
    {
      # The router's own CAPsMAN talks to itself over loopback (HOM-190).
      key = "input_loopback";
      chain = "input";
      action = "accept";
      dst_address = "127.0.0.1";
      comment = "input: accept to loopback (CAPsMAN)";
    }
    {
      # Redundant while LAN input is not dropped at all (the final drop is
      # !LAN), but it pins the intent: when HOM-82 makes the final input drop
      # unconditional, management from LAN is already accepted before it.
      key = "input_management";
      chain = "input";
      action = "accept";
      protocol = "tcp";
      dst_port = "22,443,8291";
      in_interface_list = lanList;
      comment = "input: accept management from LAN (SSH, www-ssl/REST, WinBox)";
    }
    {
      # Only new WAN input reaches this rule: established, invalid and ICMP
      # are decided above. So it logs exactly what the next rule drops,
      # rate-limited.
      key = "input_wan_log";
      chain = "input";
      action = "log";
      in_interface_list = wanList;
      limit = "10/1m,20:packet";
      log_prefix = "wan-in-drop";
      comment = "input: log WAN drops, rate-limited";
    }
    {
      key = "input_not_lan";
      chain = "input";
      action = "drop";
      in_interface_list = notLan;
      comment = "input: drop all not coming from LAN";
    }
    {
      key = "forward_fasttrack";
      chain = "forward";
      action = "fasttrack-connection";
      connection_state = "established,related";
      # No hw_offload: this router's REST API rejects it ("unknown parameter
      # hw-offload").
      comment = "forward: fasttrack established, related";
    }
    {
      key = "forward_established";
      chain = "forward";
      action = "accept";
      connection_state = "established,related,untracked";
      comment = "forward: accept established, related, untracked";
    }
    {
      key = "forward_invalid";
      chain = "forward";
      action = "drop";
      connection_state = "invalid";
      comment = "forward: drop invalid";
    }
    {
      # No port forwards: from WAN, only replies (accepted above) get in.
      key = "forward_not_lan";
      chain = "forward";
      action = "drop";
      in_interface_list = notLan;
      comment = "forward: drop all not coming from LAN";
    }
  ];

  filterAddress = key: "routeros_ip_firewall_filter.${key}";
  keys = map (rule: rule.key) filterRules;
  previous = lib.listToAttrs (
    lib.zipListsWith (key: prev: lib.nameValuePair key prev) (lib.tail keys) (lib.init keys)
  );
in
{
  # Defconf's lists and members, adopted: mac-winbox and neighbor discovery
  # already use them, and new lists of the same names would collide. Once in
  # state these blocks do nothing; they stay so that a fresh state (a lost
  # state key) imports them again. Should `field=value` fail at plan time, use
  # the `*N` ids from `/interface list print show-ids` and
  # `/interface list member print show-ids`.
  importBlocks = [
    {
      to = "routeros_interface_list.wan";
      id = "name=WAN";
    }
    {
      to = "routeros_interface_list.lan";
      id = "name=LAN";
    }
    {
      to = "routeros_interface_list_member.wan_ether1";
      id = "interface=ether1";
    }
    {
      to = "routeros_interface_list_member.lan_bridge";
      id = "interface=bridge";
    }
  ];

  resource = {
    # Renaming a list forces a replace (provider 1.99.1), which would take
    # every rule's list away mid-apply: prevent_destroy makes such a plan fail.
    routeros_interface_list = {
      wan = {
        name = "WAN";
        comment = "WAN, tofunix network/firewall.nix";
        lifecycle.prevent_destroy = true;
      };
      lan = {
        name = "LAN";
        comment = "LAN, tofunix network/firewall.nix";
        lifecycle.prevent_destroy = true;
      };
    };

    routeros_interface_list_member = {
      # ether1 stays beside the PPPoE interface: in bridge mode the HT box may
      # still talk on it.
      wan_ether1 = {
        list = wanList;
        interface = "ether1";
        comment = "WAN uplink (staging: the HT LAN)";
      };
      wan_pppoe = {
        list = wanList;
        interface = "\${routeros_interface_pppoe_client.wan.name}";
        comment = "WAN, PPPoE to HT";
      };
      # If bridge left LAN even briefly, every !LAN drop would hit the LAN,
      # tofu's own session included, and MAC WinBox would go with it.
      # prevent_destroy stops a replace; an in-place edit (another
      # `interface`, `disabled`) is refused by the check instead. HOM-82
      # replaces this deliberately.
      lan_bridge = {
        list = lanList;
        interface = "bridge";
        comment = "LAN bridge";
        lifecycle.prevent_destroy = true;
      };
    };

    routeros_ip_firewall_filter = lib.listToAttrs (
      map (rule: {
        name = rule.key;
        value =
          removeAttrs rule [ "key" ]
          // lib.optionalAttrs (previous ? ${rule.key}) {
            depends_on = [ (filterAddress previous.${rule.key}) ];
          };
      }) filterRules
    );

    # Moves every rule but the last before the last, in this order; rules
    # outside the sequence (the dynamic fasttrack counter) are left alone.
    routeros_move_items.filter = {
      resource_path = "/ip/firewall/filter";
      sequence = map (key: "\${${filterAddress key}.id}") keys;
    };

    # Out to WAN only: no LAN-to-LAN masquerade and no hairpin (Caddy keys on
    # the CI slots' source addresses), no dst-nat, no port forwards. One rule,
    # so nothing to order.
    routeros_ip_firewall_nat.masquerade = {
      chain = "srcnat";
      action = "masquerade";
      out_interface_list = wanList;
      comment = "masquerade out to WAN";
    };
  };
}
