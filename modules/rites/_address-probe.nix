# The CI SNAT addresses' duplicate-address probe, shared by the node SNAT
# unit (taghmata/node.nix), the slot preflight and the trusted egress start
# (forgejo-runner-ephemeral.nix). `ci-address-probe INTERFACE ADDRESS` exits
# 0 when the address is free, 1 on a conflict and 2 (or arping's own code)
# when the probe fails: arping -D's meanings, so callers keep their branches.
#
# A node with a second NIC on the same L2 (luna's enp2s0, the Longhorn NIC)
# answers ARP for every local address with arp_ignore = 0, the dummy's /32s
# included. Those replies are this host's own and don't count; node
# networking stays as it is. arping -D stops at the first reply, so one local
# reply proves nothing about the other hosts: a second, non-DAD probe then
# collects every reply for 3 s, and any MAC that isn't this host's, or a
# reply it can't read, is a conflict. Fail closed.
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
    runtimeInputs = [pkgs.gawk pkgs.gnugrep pkgs.coreutils];
    text = ''
      if (( $# != 2 )); then
        echo "usage: ci-address-probe INTERFACE ADDRESS" >&2
        exit 2
      fi
      interface=$1
      address=$2
      prefix="duplicate-address probe for $address on $interface"

      # This host's MACs in any state, "<mac> <interface>" per line.
      if ! links=$(${ip} -o link show); then
        echo "$prefix: cannot list this host's interfaces" >&2
        exit 2
      fi
      local_macs=$(awk '{
        name = $2; sub(/:$/, "", name); sub(/@.*/, "", name)
        for (i = 3; i < NF; i++)
          if ($i == "link/ether" && $(i + 1) != "00:00:00:00:00:00") print tolower($(i + 1)), name
      }' <<< "$links")

      # Every reply arping printed must carry a MAC of this host; sets
      # `answered`. A foreign, unreadable or uncounted reply returns 1.
      answered=""
      only_local() {
        local output=$1 received replies macs count mac name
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
        while read -r mac; do
          [[ -n "$mac" ]] || continue
          name=$(awk -v mac="$mac" '$1 == mac {print $2; exit}' <<< "$local_macs")
          if [[ -z "$name" ]]; then
            echo "$prefix: reply from foreign $mac; conflict" >&2
            return 1
          fi
          [[ "$answered" == *" $name ($mac)"* ]] || answered+=" $name ($mac)"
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
      only_local "$output" || exit 1
      echo "$prefix: reply from this host's own$answered, ARP flux; probing for other replies" >&2

      # Stage 2: the same probe (sender 0.0.0.0) in non-DAD mode, which keeps
      # collecting replies until the deadline; -b keeps every probe broadcast
      # instead of unicast to the first replier.
      status=0
      output=$(${arping} -b -w 3 -s 0.0.0.0 -I "$interface" "$address") || status=$?
      # Exit 1 is "no reply" here, which only_local accepts with no MACs.
      if (( status > 1 )); then
        printf '%s\n' "$output" >&2
        echo "$prefix: arping failed (exit $status)" >&2
        exit "$status"
      fi
      only_local "$output" || exit 1
      echo "$prefix: only this host's own interfaces answer''${answered:-: none}; address free" >&2
    '';
  }
