{ topology }:
let
  firewallUnit = "offsite-monitoring-firewall.service";
  shipping = import ../modules/cartographa/_journal-shipping.nix;
  provisioned = {
    assertion = topology.ready;
    message = "Off-site monitoring hosts are enabled: provision the Clan WireGuard network and key vars for every participant before building these hosts.";
  };
in
{
  _class = "clan.service";
  manifest.name = "offsite-monitoring";
  manifest.readme = "Pull node metrics from dedicated Clan WireGuard controller addresses.";

  roles.exporter = {
    description = "Export metrics only on this controller's overlay address.";
    perInstance.nixosModule =
      {
        self,
        config,
        lib,
        ...
      }:
      let
        host = config.networking.hostName;
      in
      {
        imports = [ self.nixosModules.node-exporter ];
        assertions = [ provisioned ];
        # Scrapes terminate on the controller; it does not route between peers.
        boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = lib.mkForce 0;
        services.imperium.nodeExporter = {
          port = topology.exporterPort;
          overlay = {
            inherit (topology) interface;
            address = topology.controllerAddress host;
            source = topology.peerAddress host;
          };
        };
      };
  };

  roles.gateway = {
    description = "Allow the cluster to pull off-site metrics without routing the LAN into the overlay.";
    perInstance.nixosModule =
      {
        self,
        config,
        lib,
        pkgs,
        ...
      }:
      let
        cfg = config.services.imperium.offsiteTunnelWatchdog;
        inherit (topology) interface gatewayPort gatewayAltPort;
        journalPeers = lib.mapAttrsToList (host: _: {
          source = topology.controllerAddress host;
          address = topology.peerAddress host;
        }) topology.controllers;
        journalRelayConfig = pkgs.writeText "offsite-journal-relay.Caddyfile" ''
          {
            admin off
            persist_config off
          }

          http://:${toString shipping.relayPort} {
            bind ${lib.concatMapStringsSep " " (peer: "[${peer.address}]") journalPeers}
            @upload {
              method POST
              path ${lib.concatStringsSep " " shipping.ingestPaths}
            }
            handle @upload {
              reverse_proxy https://${self.lib.vips.traefik} {
                header_up Host ${shipping.host}
                transport http {
                  tls_server_name ${shipping.host}
                }
              }
            }
            respond 404
          }
        '';
        # Self-heal for the home router keeping a stale NAT/SNAT entry for the
        # gateway's WireGuard source port after a home public-IP change. A new
        # source port is a new 5-tuple, so the router builds a fresh NAT entry
        # with the new address; taking the link down does not expire the old
        # entry because the 25 s keepalives keep refreshing it. Gateway only.
        watchdog = pkgs.writeShellScript "offsite-tunnel-watchdog" ''
          iface=${interface}
          primary=${toString gatewayPort}
          alternate=${toString gatewayAltPort}
          staleAfter=${toString cfg.staleAfter}
          debounce=${toString cfg.debounce}
          state=/run/offsite-tunnel-watchdog.last-rotation

          # Only act while the overlay link exists and is administratively up;
          # a down overlay (failed isolation service) is not a NAT problem.
          ip link show dev "$iface" >/dev/null 2>&1 || exit 0
          ip link show dev "$iface" | grep -Eq '<[^>]*\bUP\b[^>]*>' || exit 0

          # A dead uplink cannot be fixed by a new source port; require a
          # default route before rotating.
          ip route show default | grep -q . || exit 0

          handshakes=$(wg show "$iface" latest-handshakes)
          [ -n "$handshakes" ] || exit 0

          now=$(date +%s)
          allStale=1
          ages=""
          while read -r _key ts; do
            [ -n "$ts" ] || continue
            if [ "$ts" -eq 0 ]; then age=$now; else age=$((now - ts)); fi
            ages="$ages $age"
            if [ "$ts" -ne 0 ] && [ "$age" -lt "$staleAfter" ]; then allStale=0; fi
          done <<< "$handshakes"
          [ "$allStale" -eq 1 ] || exit 0

          # Debounce: never rotate again within $debounce of the last rotation.
          if [ -f "$state" ]; then
            last=$(cat "$state")
            if [ $((now - last)) -lt "$debounce" ]; then exit 0; fi
          fi

          current=$(wg show "$iface" listen-port)
          if [ "$current" = "$primary" ]; then next=$alternate; else next=$primary; fi
          wg set "$iface" listen-port "$next"
          printf '%s\n' "$now" > "$state"
          printf 'offsite-tunnel-watchdog: rotated listen-port %s -> %s; handshake ages (s):%s\n' "$current" "$next" "$ages"
        '';
      in
      {
        options.services.imperium.offsiteTunnelWatchdog = {
          staleAfter = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 300;
            description = "Rotate only when every peer's last handshake is at least this many seconds old. A 0 timestamp (never handshaked) always counts as stale.";
          };
          debounce = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 300;
            description = "Minimum seconds between listen-port rotations; the last-rotation timestamp lives in /run.";
          };
        };

        imports = [
          self.nixosModules.offsite-scrape-proxy
          (import ../modules/rites/_offsite-firewall.nix {
            inherit interface;
            journalRelay = {
              port = shipping.relayPort;
              peers = journalPeers;
            };
          })
        ];
        config = {
          assertions = [ provisioned ];
          # Reserve UDP 51820 for Newt; no firewall opening for this peer port.
          networking.wireguard.interfaces.${topology.interface}.listenPort = topology.gatewayPort;
          services.imperium.offsiteScrapeProxy = {
            enable = true;
            listenAddress = topology.gatewayAddress;
            port = topology.proxyPort;
            inherit (topology) scrapeSources;
            targets = lib.mapAttrs (host: _: topology.target host) topology.controllers;
          };
          systemd.services.offsite-scrape-proxy = {
            bindsTo = [ firewallUnit ];
            after = [ firewallUnit ];
            wantedBy = lib.mkForce [ firewallUnit ];
          };

          # No forwarding and no general-purpose proxy: only the two WireGuard
          # peers can POST the exact ingest paths to the fixed, TLS-verified VIP.
          systemd.services.offsite-journal-relay = {
            description = "Relay off-site journals to VictoriaLogs";
            bindsTo = [ firewallUnit ];
            after = [ firewallUnit ];
            # The firewall unit pulls it in at boot; multi-user.target makes a
            # deploy start it too, since switching never re-runs the already
            # active firewall oneshot (#418 added the unit but never ran it).
            wantedBy = [
              firewallUnit
              "multi-user.target"
            ];
            # Networkd may assign the /128s after the firewall raises the link.
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              ExecStart = "${lib.getExe pkgs.caddy} run --config ${journalRelayConfig} --adapter caddyfile";
              Restart = "on-failure";
              RestartSec = "10s";
              DynamicUser = true;
              NoNewPrivileges = true;
              ProtectSystem = "strict";
              ProtectHome = true;
            };
          };

          # Timer-driven oneshot; it never runs on the controller (VPS) roles.
          # The alternate source port needs no firewall change: the isolation
          # firewall only filters IPv6 on the overlay, and the host firewall
          # allows outbound UDP plus its conntrack-established replies.
          systemd.services.offsite-tunnel-watchdog = {
            description = "Rotate the offsite-mon listen port when every peer handshake is stale (home NAT self-heal)";
            after = [
              firewallUnit
              "network-online.target"
            ];
            wants = [ "network-online.target" ];
            path = [
              pkgs.wireguard-tools
              pkgs.iproute2
              pkgs.coreutils
              pkgs.gnugrep
            ];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = watchdog;
            };
          };
          systemd.timers.offsite-tunnel-watchdog = {
            description = "Run the offsite-mon tunnel self-heal watchdog every 2 minutes";
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnBootSec = "2min";
              OnUnitActiveSec = "2min";
              AccuracySec = "15s";
            };
          };
        };
      };
  };
}
