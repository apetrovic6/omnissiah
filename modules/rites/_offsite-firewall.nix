{
  interface,
  exporter ? null,
  journalRelay ? null,
  enable ? true,
}:
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  inherit (lib) mkIf optionalString concatMapStrings;
  inherit (config.networking) firewall wireguard;
  device = "${utils.escapeSystemdPath "/sys/subsystem/net/devices/${interface}"}.device";
  chain = "offsite-mon-input";
  iptExporter = optionalString (exporter != null) ''
    -A ${chain} -s ${exporter.source}/128 -d ${exporter.address}/128 -p tcp --dport ${toString exporter.port} -j ACCEPT
  '';
  iptJournalRelay = optionalString (journalRelay != null) (
    concatMapStrings (peer: ''
      -A ${chain} -s ${peer.source}/128 -d ${peer.address}/128 -p tcp --dport ${toString journalRelay.port} -j ACCEPT
    '') journalRelay.peers
  );
  firewallScript = ''
    # Restore atomically, replacing only our input chain and inserting
    # missing hooks without flushing any other chains or changing policy.
    {
      cat <<'RULES'
    *filter
    :${chain} - [0:0]
    -A ${chain} -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    -A ${chain} -p ipv6-icmp --icmpv6-type destination-unreachable -j ACCEPT
    -A ${chain} -p ipv6-icmp --icmpv6-type packet-too-big -j ACCEPT
    -A ${chain} -p ipv6-icmp --icmpv6-type time-exceeded -j ACCEPT
    -A ${chain} -p ipv6-icmp --icmpv6-type parameter-problem -j ACCEPT
    ${iptExporter}${iptJournalRelay}
    -A ${chain} -j DROP
    RULES
      if ! ip6tables -w -C INPUT -i ${interface} -j ${chain} 2>/dev/null; then
        printf '%s\n' '-I INPUT -i ${interface} -j ${chain}'
      fi
      for direction in -i -o; do
        if ! ip6tables -w -C FORWARD "$direction" ${interface} -j DROP 2>/dev/null; then
          printf '%s\n' "-I FORWARD $direction ${interface} -j DROP"
        fi
      done
      printf '%s\n' COMMIT
    } | ip6tables-restore --wait --noflush
  '';
in
{
  config = mkIf enable {
    assertions = [
      {
        assertion = firewall.enable && config.networking.enableIPv6 && firewall.backend == "iptables";
        message = "The off-site monitoring overlay requires IPv6 and the NixOS iptables firewall.";
      }
      {
        assertion =
          wireguard.enable && wireguard.useNetworkd && builtins.hasAttr interface wireguard.interfaces;
        message = "The off-site monitoring overlay requires the WireGuard interface ${interface} to be configured with the networkd backend.";
      }
    ];

    # The WireGuard backend generates this network. Let networkd configure
    # addresses and routes, but only the overlay firewall may raise the link.
    systemd.network.networks."40-${interface}".linkConfig = {
      ActivationPolicy = "manual";
      RequiredForOnline = false;
    };

    systemd.services.offsite-monitoring-firewall = {
      description = "Activate and constrain the off-site monitoring overlay";
      wantedBy = [ device ];
      bindsTo = [ device ];
      after = [
        device
        "firewall.service"
      ];
      path = [
        firewall.package
        pkgs.iproute2
      ];
      reloadIfChanged = true;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${firewallScript}
        ip link set dev ${interface} up
      '';
      reload = firewallScript;
      # ExecStopPost also runs after a failed start. Never remove the rules
      # while a surviving link could still carry traffic.
      postStop = ''
        if [ -e /sys/class/net/${interface} ]; then
          ip link set dev ${interface} down || [ ! -e /sys/class/net/${interface} ]
        fi

        {
          printf '%s\n' '*filter'
          if ip6tables -w -C INPUT -i ${interface} -j ${chain} 2>/dev/null; then
            printf '%s\n' '-D INPUT -i ${interface} -j ${chain}'
          fi
          for direction in -i -o; do
            if ip6tables -w -C FORWARD "$direction" ${interface} -j DROP 2>/dev/null; then
              printf '%s\n' "-D FORWARD $direction ${interface} -j DROP"
            fi
          done
          if ip6tables -w -S ${chain} >/dev/null 2>&1; then
            printf '%s\n' '-F ${chain}' '-X ${chain}'
          fi
          printf '%s\n' COMMIT
        } | ip6tables-restore --wait --noflush
      '';
    };
  };
}
