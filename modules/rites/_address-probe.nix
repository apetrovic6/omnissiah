# The CI SNAT addresses' duplicate-address probe, shared by the node SNAT
# unit (taghmata/node.nix), the slot preflight and the trusted egress start
# (forgejo-runner-ephemeral.nix). `ci-address-probe INTERFACE ADDRESS` exits
# 0 when the address is free, 1 on a conflict and 2 (or arping's own code)
# when the probe fails or is inconclusive: arping -D's meanings, so callers
# keep their branches.
#
# A node with a second NIC on the same L2 (luna's enp2s0, the Longhorn NIC)
# answers ARP for every local address with arp_ignore = 0, the dummy's /32s
# included. The SNAT unit's ARP table stops that for the CI /32s; this probe
# is the defence in depth for when it isn't in place (a leftover dummy, a
# hand-removed table). A reply counts as this host's own only from a
# physical NIC (no rtnetlink link kind: not veth, tap, bridge, dummy,
# Calico's ee:ee:ee:ee:ee:ee) while the address is configured here.
#
# arping -D stops at the first reply, so one local reply proves nothing about
# the other hosts: a second, non-DAD probe then collects every reply for 3 s.
# It must have sent a probe and heard the stage-1 interface again, or it was
# blind. Any other MAC, or a reply it can't read, is a conflict. Fail closed.
#
# Tools are arguments so checks can pass stand-ins. Not callPackage: it
# would fill `arping` from nixpkgs' other arping.
{
  lib,
  pkgs,
  tools ? {},
}: let
  arping = tools.arping or (lib.getExe' pkgs.iputils "arping");
  ip = tools.ip or (lib.getExe' pkgs.iproute2 "ip");
in
  pkgs.writeShellApplication {
    name = "ci-address-probe";
    runtimeInputs = [pkgs.gawk pkgs.gnugrep pkgs.coreutils pkgs.jq];
    text = ''
      export LC_ALL=C
      if (( $# != 2 )); then
        echo "usage: ci-address-probe INTERFACE ADDRESS" >&2
        exit 2
      fi
      interface=$1
      address=$2
      prefix="duplicate-address probe for $address on $interface"

      # This host's Ethernet links in any state, "<mac> <name> <kind>" per
      # line; kind "-" is a physical NIC (no rtnetlink link kind).
      links() {
        local json
        json=$(${ip} -d -j link show) || return 1
        jq -r '.[] | select(.link_type == "ether")
          | "\(.address | ascii_downcase) \(.ifname) \(.linkinfo.info_kind // "-")"' <<< "$json"
      }

      # Every reply arping printed must carry the MAC of one of this host's
      # physical NICs; sets `answered` and `seen`. Returns 1 on any other,
      # unreadable or uncounted reply.
      answered=""
      seen=""
      only_local() {
        local output=$1 received replies macs count mac name kind
        received=$(awk '$1 == "Received" && $3 ~ /^response/ {print $2}' <<< "$output")
        replies=$(grep -cE '^(Unicast|Broadcast) ' <<< "$output" || true)
        macs=$(awk -v address="$address" '
          ($1 == "Unicast" || $1 == "Broadcast") && $3 == "from" && $4 == address \
            && $5 ~ /^\[([0-9A-Fa-f][0-9A-Fa-f]:){5}[0-9A-Fa-f][0-9A-Fa-f]\]$/ {
            print tolower(substr($5, 2, 17))
          }' <<< "$output")
        count=$(grep -c . <<< "$macs" || true)
        if [[ -z "$received" || "$received" != "$replies" || "$replies" != "$count" ]]; then
          echo "$prefix: unreadable reply (received ''${received:-?}, $replies reply line(s), $count MAC(s)); conflict" >&2
          return 1
        fi
        answered=""
        seen=""
        while read -r mac; do
          [[ -n "$mac" ]] || continue
          read -r name kind < <(awk -v mac="$mac" '$1 == mac {print $2, $3; exit}' <<< "$local_links") || true
          if [[ -z "''${name:-}" ]]; then
            echo "$prefix: reply from foreign $mac; conflict" >&2
            return 1
          elif [[ "$kind" != - || "$mac" == ee:ee:ee:ee:ee:ee ]]; then
            echo "$prefix: reply from $mac on this host's virtual $name ($kind), not a physical NIC; conflict" >&2
            return 1
          elif [[ -z "$configured" ]]; then
            echo "$prefix: reply from this host's own $name ($mac), but $address is not configured here; conflict" >&2
            return 1
          fi
          [[ "$answered" == *" $name ($mac)"* ]] || answered+=" $name ($mac)"
          seen+="$mac"$'\n'
          name=""
        done <<< "$macs"
      }

      # Stage 1: the RFC 5227 probe, exiting at the first reply.
      status=0
      output=$(${arping} -D -c 2 -w 3 -I "$interface" "$address") || status=$?
      if (( status == 0 )); then
        exit 0
      elif (( status != 1 )); then
        printf '%s\n' "$output" >&2
        echo "$prefix: arping failed (exit $status)" >&2
        exit "$status"
      fi
      if ! local_links=$(links); then
        echo "$prefix: cannot list this host's interfaces" >&2
        exit 2
      fi
      if ! configured=$(${ip} -4 -o address show to "$address/32"); then
        echo "$prefix: cannot list this host's addresses" >&2
        exit 2
      fi
      only_local "$output" || exit 1
      first=$seen
      echo "$prefix: reply from this host's own$answered, ARP flux; probing for other replies" >&2

      # Stage 2: the same probe (sender 0.0.0.0) in non-DAD mode, which keeps
      # collecting replies until the deadline; -b keeps every probe broadcast
      # instead of unicast to the first replier. Exit 1 is "no reply".
      status=0
      output=$(${arping} -b -w 3 -s 0.0.0.0 -I "$interface" "$address") || status=$?
      if (( status > 1 )); then
        printf '%s\n' "$output" >&2
        echo "$prefix: arping failed (exit $status)" >&2
        exit "$status"
      fi
      sent=$(awk '$1 == "Sent" && $3 == "probes" {print $2}' <<< "$output")
      if [[ ! "$sent" =~ ^[0-9]+$ ]] || (( sent < 1 )); then
        echo "$prefix: the second probe sent nothing; inconclusive" >&2
        exit 2
      fi
      only_local "$output" || exit 1
      # The interface that answered stage 1 must answer again: otherwise
      # this probe may not have heard the LAN at all.
      while read -r mac; do
        [[ -z "$mac" || "$seen" == *"$mac"* ]] && continue
        echo "$prefix: this host's $mac answered the first probe but not the second; inconclusive" >&2
        exit 2
      done <<< "$first"
      echo "$prefix: only this host's own interfaces answer$answered; address free" >&2
    '';
  }
