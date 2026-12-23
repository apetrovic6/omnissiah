{ self, ... }:
{
  perSystem =
    {
      lib,
      pkgs,
      system,
      ...
    }:
    let
      fixture = ./_offsite-fixture;
      hosts = {
        alfrost.ip = "192.0.2.10";
        cypramundi.ip = "192.0.2.20";
        servitor.ip = "192.168.50.1";
        luna.ip = "192.168.50.10";
        terra.ip = "192.168.50.12";
        sol.ip = "192.168.50.13";
        mars.ip = "192.168.50.14";
        lucius.ip = "192.168.50.15";
      };
      machines = {
        alfrost.tags = [ "offsite" ];
        cypramundi.tags = [ "offsite" ];
        servitor = { };
      };
      vars.machine =
        host: generator: file:
        fixture + "/vars/per-machine/${host}/${generator}/${file}/value";
      topology = import ../cartographa/_offsite-monitoring.nix {
        inherit
          lib
          hosts
          machines
          vars
          ;
        enableHosts = true;
      };
      clan =
        (self.inputs.clan-core.lib.clan {
          inherit self;
          directory = fixture;
          meta.name = "offsite-fixture";
          inventory = { inherit machines; };
          imports = [ (import ../stc/_offsite-inventory.nix { inherit topology; }) ];
        }).config;

      inherit (topology)
        interface
        controllerPort
        gatewayPort
        gatewayAltPort
        exporterPort
        proxyPort
        proxyUrl
        ;
      # Shorter than production (300 s) so the stale-handshake case is testable
      # quickly, but still above WireGuard's ~120 s rekey interval so a healthy
      # tunnel never looks stale.
      watchdogStaleAfter = 150;
      gatewayWan = "192.0.2.30";
      gatewayLan = topology.gatewayAddress;
      gatewayLan6 = "fd42:6f66:6c61::1";
      lanProbe = "fd42:6f66:6c62::2";
      scrapeClient = hosts.luna.ip;
      unauthorizedClient = "192.168.50.11";

      # Publicly known test keys; the fixture must never be deployed.
      privateKeys = {
        alfrost = "p1/xaHzRBijmFGPrxTTAe/LipiM0pQzU9BdXrwXk6bg=";
        cypramundi = "V7L6QK4ugLumGNlEnAGB6X1IjOQ5AAXUlnB5kBE+AZ4=";
        servitor = "XxQLol4OO5LlQbH9ywJ33PesTuwxmm1iHvm7mVwwgLQ=";
        legacy = "H38kc0BSEOUAaz5pBeAO7Vdkt7ojCqKU0OPbFgKAF5E=";
      };
      keyFile = name: toString (pkgs.writeText "${name}-wireguard-fixture-key" privateKeys.${name});
      gatewayKey = builtins.readFile (
        vars.machine topology.gateway "wireguard-keys-${interface}" "publickey"
      );
      gatewayRanges = lib.mapAttrsToList (
        host: _:
        "${lib.concatStringsSep ":" (lib.take 6 (lib.splitString ":" (topology.peerAddress host)))}::/96"
      ) topology.controllers;
      targets = lib.mapAttrs (host: _: topology.target host) topology.controllers;
      ipv4 = address: {
        inherit address;
        prefixLength = 24;
      };
      overlayNode = name: {
        imports = [ clan.nixosModules."clan-machine-${name}" ];
        # Keep real Clan public vars and networkd credential loading; do not
        # generate vars or require a secret store on the test host.
        networking.wireguard.interfaces.${interface}.privateKeyFile = lib.mkForce (keyFile name);
      };
      controller = name: {
        imports = [ (overlayNode name) ];
        virtualisation.interfaces.wan.vlan = 1;
        networking.interfaces.wan.ipv4.addresses = [ (ipv4 topology.controllers.${name}) ];
      };
      firewallFailureMarker = "/run/fail-offsite-monitoring-firewall";
      failFirewallAtBoot = {
        systemd.tmpfiles.rules = [ "f ${firewallFailureMarker} 0644 root root - -" ];
        systemd.services.offsite-monitoring-firewall.preStart = "test ! -e ${firewallFailureMarker}";
      };
      busybox = lib.getExe' pkgs.busybox "busybox";
      ip = lib.getExe' pkgs.iproute2 "ip";
    in
    lib.mkIf (system == "x86_64-linux") {
      checks.offsite-monitoring-vm = pkgs.testers.runNixOSTest {
        name = "offsite-monitoring";
        node.specialArgs = clan.specialArgs // {
          inherit (self.inputs) clan-core;
        };
        defaults = {
          networking.useDHCP = false;
          networking.useNetworkd = true;
          networking.firewall.backend = "iptables";
          environment.systemPackages = [ pkgs.curl ];
        };
        nodes = {
          alfrost = {
            imports = [ (controller "alfrost") ];
            networking.wireguard.interfaces.wg0 = {
              privateKeyFile = keyFile "legacy";
              ips = [ "100.89.128.1/24" ];
              listenPort = 51820;
            };
            networking.firewall.allowedUDPPorts = [ 51820 ];
          };
          cypramundi = {
            imports = [
              (controller "cypramundi")
              failFirewallAtBoot
            ];
          };
          servitor = {
            imports = [
              (overlayNode topology.gateway)
              failFirewallAtBoot
            ];
            # Inert listener on Newt's reserved UDP port, with no peers.
            networking.wireguard.interfaces.wg0 = {
              privateKeyFile = keyFile "legacy";
              listenPort = 51820;
            };
            virtualisation.interfaces = {
              wan.vlan = 1;
              lan.vlan = 2;
            };
            networking.interfaces = {
              wan.ipv4.addresses = [ (ipv4 gatewayWan) ];
              lan.ipv4.addresses = [ (ipv4 gatewayLan) ];
              lan.ipv6.addresses = [
                {
                  address = gatewayLan6;
                  prefixLength = 64;
                }
              ];
            };
            # Keep an unrelated LAN service open and routing enabled so the
            # tunnel's separate input and forwarding filters are exercised.
            networking.firewall.allowedTCPPorts = [ 8080 ];
            boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = 1;
            # Watchdog: shorten the staleness threshold and give the gateway a
            # default route (its uplink) so the self-heal precondition holds.
            services.imperium.offsiteTunnelWatchdog.staleAfter = watchdogStaleAfter;
            networking.defaultGateway = {
              address = "192.0.2.1";
              interface = "wan";
            };
          };
          prometheus = {
            virtualisation.interfaces.lan.vlan = 2;
            # Only the three overlay hosts run networkd. The scraper models
            # an IPv4-only pod, not a fourth NixOS WireGuard participant.
            networking.useNetworkd = lib.mkForce false;
            networking.enableIPv6 = false;
            networking.interfaces.lan.ipv4.addresses = map ipv4 [
              scrapeClient
              unauthorizedClient
            ];
            environment.systemPackages = [ pkgs.jq ];
            services.prometheus = {
              enable = true;
              listenAddress = "127.0.0.1";
              globalConfig = {
                scrape_interval = "3s";
                scrape_timeout = "2s";
              };
              scrapeConfigs = lib.mapAttrsToList (host: target: {
                job_name = "${host}-node";
                proxy_url = proxyUrl;
                metrics_path = "/metrics";
                honor_timestamps = false;
                static_configs = [
                  {
                    targets = [ target ];
                    labels = {
                      inherit host;
                      instance = host;
                    };
                  }
                ];
              }) targets;
            };
          };
        };
        testScript = ''
          import json
          from contextlib import contextmanager
          from shlex import quote

          # Generous: these only wait for something that must happen. Four VMs on a
          # loaded two-core CI slot missed a 20 s wait (Machines run 337, 2026-12-10).
          WAIT = 120

          # Start the QEMU monitor connections serially; the guests still boot
          # concurrently after start() returns.
          for machine in (alfrost, cypramundi, servitor, prometheus):
              machine.start()
          prometheus.wait_for_unit("prometheus.service")
          prometheus.succeed('test -z "$(ip -6 address show)"')

          networkd_unit = "systemd-networkd.service"
          networkd_sockets = " ".join(
              f"systemd-networkd{suffix}.socket"
              for suffix in ["", "-varlink", "-varlink-metrics", "-resolve-hook"]
          )
          exporter_unit = "prometheus-node-exporter.service"
          proxy_unit = "offsite-scrape-proxy.service"
          isolation_unit = "offsite-monitoring-firewall.service"
          gateway_ranges = ${builtins.toJSON gatewayRanges}
          isolation_hooks = (
              "INPUT -i ${interface} -j offsite-mon-input",
              "FORWARD -i ${interface} -j DROP",
              "FORWARD -o ${interface} -j DROP",
          )
          gated_hosts = (
              (cypramundi, exporter_unit, ${toString exporterPort}),
              (servitor, proxy_unit, ${toString proxyPort}),
          )

          def check_isolation_absent(machine):
              machine.fail(*(f"ip6tables -w -C {hook}" for hook in isolation_hooks))
              machine.fail("ip6tables -w -S offsite-mon-input")
              machine.succeed("ip6tables -w -C INPUT -j nixos-fw")

          def check_overlay_disabled(machine, workload, port):
              link, = json.loads(machine.succeed("ip -j link show dev ${interface}"))
              assert "UP" not in link["flags"], link
              check_isolation_absent(machine)
              machine.succeed(f"systemctl show --property=ActiveState --value {workload} | grep -Fx inactive")
              assert not machine.succeed(f"ss -H -ltn 'sport = :{port}'").strip()

          def wait_uplinks():
              for machine, peer in [(cypramundi, "${gatewayWan}"), (servitor, "${hosts.cypramundi.ip}")]:
                  machine.wait_for_unit(networkd_unit, timeout=WAIT)
                  machine.wait_until_succeeds(f"ping -n -I wan -c 1 -W 1 {peer}", timeout=WAIT)

          def wait_overlay(machine):
              machine.wait_for_unit(networkd_unit)
              machine.wait_until_succeeds(
                  "networkctl --no-pager status ${interface} | grep -F 'routable (configured)'",
                  timeout=WAIT,
              )
              machine.wait_for_unit(isolation_unit)
              machine.succeed(*(f"ip6tables -w -C {hook}" for hook in isolation_hooks))

          def remove_overlay(machine):
              # Stop socket activation as well: otherwise networkd can
              # recreate the netdev concurrently with the link removal.
              machine.succeed(
                  f"systemctl stop {networkd_unit} {networkd_sockets}",
                  f"systemctl is-active --quiet {isolation_unit}",
                  "ip link delete dev ${interface}",
              )
              machine.fail("ip link show ${interface}")
              for unit in (exporter_unit, isolation_unit):
                  machine.wait_until_succeeds(
                      f"systemctl show --property=ActiveState --value {unit} | grep -Fx inactive",
                      timeout=WAIT,
                  )
              check_isolation_absent(machine)

          def restore_overlay(machine):
              machine.succeed(f"systemctl start {networkd_sockets} {networkd_unit}")
              wait_overlay(machine)
              machine.wait_for_unit(exporter_unit)
              assert machine.succeed("wg show ${interface} listen-port").strip() == "${toString controllerPort}"
              machine.succeed(
                  "wg show ${interface} peers | grep -Fx '${gatewayKey}'",
                  "ip -4 route get ${gatewayWan}",
              )

          @contextmanager
          def open_overlay(machine, *rules):
              # Insert only the test flow ahead of the production isolation jump.
              for rule in rules:
                  machine.succeed(f"ip6tables -w -I {rule} -j ACCEPT")
              try:
                  yield
              finally:
                  for rule in reversed(rules):
                      machine.succeed(f"ip6tables -w -D {rule} -j ACCEPT")

          def query(expression, predicate):
              predicate = quote(f'.status == "success" and (.data.result | ({predicate}))')
              try:
                  prometheus.wait_until_succeeds(
                      f"curl -fsSG --data-urlencode {quote('query=' + expression)} "
                      f"http://127.0.0.1:9090/api/v1/query | jq -e {predicate}",
                      timeout=WAIT,
                  )
              except Exception:
                  for machine in (alfrost, cypramundi, servitor):
                      print(machine.execute("wg show ${interface} latest-handshakes; ip -6 route show")[1])
                  print(prometheus.execute(
                      "curl -fsS http://127.0.0.1:9090/api/v1/targets "
                      "| jq '.data.activeTargets[] | {scrapeUrl, health, lastError}'"
                  )[1])
                  raise

          def wait_up(first, second, since=None):
              expected = [
                  {"metric": {"host": host, "instance": host, "job": f"{host}-node"}, "value": value}
                  for host, value in [("alfrost", first), ("cypramundi", second)]
              ]
              expression = "up" if since is None else f"up and (timestamp(up) > {since})"
              query(
                  expression,
                  "sort_by(.metric.host) | map({metric: (.metric | del(.__name__)), value: .value[1]}) == "
                  + json.dumps(expected),
              )

          def check_legacy(machine):
              assert machine.succeed("wg show wg0 listen-port").strip() == "51820"
              machine.succeed("ss -H -lun 'sport = :51820' | grep -q 51820")

          with subtest("A firewall failure at boot leaves the uplinks usable and the overlay down"):
              for machine, workload, port in gated_hosts:
                  machine.wait_until_succeeds(f"systemctl is-failed --quiet {isolation_unit}", timeout=WAIT)
                  check_overlay_disabled(machine, workload, port)
              wait_uplinks()
              for machine, _workload, _port in gated_hosts:
                  machine.succeed(
                      "rm ${firewallFailureMarker}",
                      f"systemctl start {isolation_unit}",
                  )

          with subtest("Both jobs scrape real node metrics from the IPv4-only client"):
              for machine, address in [
                  (alfrost, "${topology.controllerAddress "alfrost"}"),
                  (cypramundi, "${topology.controllerAddress "cypramundi"}"),
              ]:
                  wait_overlay(machine)
                  machine.wait_for_unit(exporter_unit)
                  machine.succeed(f"ip -6 address show dev ${interface} | grep -F '{address}/40'")
                  assert machine.succeed("wg show ${interface} listen-port").strip() == "${toString controllerPort}"
                  allowed = dict(
                      line.split(maxsplit=1)
                      for line in machine.succeed("wg show ${interface} allowed-ips").splitlines()
                  )
                  assert sorted(allowed["${gatewayKey}"].split()) == sorted(gateway_ranges)
              wait_overlay(servitor)
              servitor.wait_for_unit(proxy_unit)
              assert servitor.succeed("wg show ${interface} listen-port").strip() == "${toString gatewayPort}"
              check_legacy(alfrost)
              check_legacy(servitor)
              wait_up("1", "1")
              query(
                  "node_uname_info",
                  "sort_by(.metric.host) | map([.metric.host, .metric.nodename, .value[1]]) == "
                  + json.dumps([["alfrost", "alfrost", "1"], ["cypramundi", "cypramundi", "1"]]),
              )

          with subtest("One controller loses its overlay without affecting the other controller or wg0"):
              remove_overlay(alfrost)
              wait_up("0", "1")
              check_legacy(alfrost)
              check_legacy(servitor)
              restore_overlay(alfrost)
              wait_up("1", "1")

          with subtest("Networkd recreates the interface, firewall and exporter and restores scrapes"):
              invocation = f"systemctl show --property=InvocationID --value {exporter_unit}"
              previous = cypramundi.succeed(invocation).strip()
              assert previous
              remove_overlay(cypramundi)
              restore_overlay(cypramundi)
              current = cypramundi.succeed(invocation).strip()
              assert current and current != previous
              wait_up("1", "1", prometheus.succeed("date +%s.%N").strip())

          with subtest("Exporters accept traffic only from the gateway over WireGuard"):
              for machine, other, target, underlay, address, other_address in [
                  (
                      alfrost, cypramundi, "${targets.alfrost}", "${hosts.alfrost.ip}",
                      "${topology.controllerAddress "alfrost"}", "${topology.controllerAddress "cypramundi"}",
                  ),
                  (
                      cypramundi, alfrost, "${targets.cypramundi}", "${hosts.cypramundi.ip}",
                      "${topology.controllerAddress "cypramundi"}", "${topology.controllerAddress "alfrost"}",
                  ),
              ]:
                  listeners = machine.succeed("ss -H -ltn 'sport = :${toString exporterPort}' | awk '{print $4}'")
                  assert listeners.strip() == target
                  servitor.fail(f"curl -fsS --max-time 2 http://{underlay}:${toString exporterPort}/metrics")
                  probe = f"curl -gfsS --max-time 2 'http://{target}/metrics' >/dev/null"
                  servitor.succeed(probe)
                  other.fail(probe)
                  with open_overlay(
                      machine,
                      f"INPUT -i ${interface} -s {other_address}/128 -d {address}/128 "
                      "-p tcp --dport ${toString exporterPort}",
                  ):
                      other.wait_until_succeeds(probe, timeout=WAIT)

          with subtest("The proxy denies unapproved sources, paths and methods"):
              curl = 'curl -gfsS --max-time 3'
              request = f'{curl} --noproxy "" --proxy ${proxyUrl}'
              metrics = "http://${targets.alfrost}/metrics"
              servitor.succeed(
                  "mkdir /run/lan-probe && echo reachable >/run/lan-probe/index.html",
                  "systemd-run --unit=ipv4-lan-probe ${busybox} httpd -f -p '${gatewayLan}:8080' -h /run/lan-probe",
              )
              prometheus.wait_until_succeeds(
                  f"{curl} --interface ${unauthorizedClient} http://${gatewayLan}:8080/ | grep -Fx reachable",
                  timeout=WAIT,
              )
              prometheus.succeed(f"{request} --interface ${scrapeClient} {quote(metrics)} >/dev/null")
              prometheus.fail(f"{request} --interface ${unauthorizedClient} {quote(metrics)}")
              servitor.succeed(f"{curl} {quote(metrics + '?extra=1')} >/dev/null")
              status = 'curl -gsS --max-time 3 --noproxy "" --proxy ${proxyUrl} -o /dev/null'
              for options, url in [
                  ("", "http://${targets.alfrost}/"),
                  ("", metrics + "?extra=1"),
                  ("", "http://${targets.alfrost}/%6Detrics"),
                  ("", "http://alfrost.invalid:9100/metrics"),
                  ("--head", metrics),
              ]:
                  assert prometheus.succeed(f"{status} -w '%{{http_code}}' {options} {quote(url)}").strip() == "403"
              connect = f"{status} -w '%{{http_connect}}' --proxytunnel {quote(metrics)}"
              assert prometheus.succeed(f"{connect} || true").strip() == "403"

          with subtest("Controller packets cannot reach gateway or forwarded LAN services over WireGuard"):
              servitor.succeed(
                  "ip netns add lan-probe",
                  "ip link add probe0 type veth peer name probe1 netns lan-probe",
                  "ip address add fd42:6f66:6c62::1/64 dev probe0 nodad && ip link set probe0 up",
                  "ip -n lan-probe address add ${lanProbe}/64 dev probe1 nodad && ip -n lan-probe link set probe1 up",
                  "ip -n lan-probe -6 route add default via fd42:6f66:6c62::1",
                  "systemd-run --unit=local-lan-probe ${busybox} httpd -f -p '[${gatewayLan6}]:8080' -h /run/lan-probe",
                  "systemd-run --unit=forwarded-lan-probe ${ip} netns exec lan-probe ${busybox} httpd -f -p '[${lanProbe}]:8080' -h /run/lan-probe",
              )
              # Give the controller a route for the probe destinations without
              # narrowing its production AllowedIPs for the gateway peer.
              alfrost.succeed(
                  "wg set ${interface} peer ${gatewayKey} allowed-ips "
                  f"{','.join(gateway_ranges)},${gatewayLan6}/128,${lanProbe}/128"
              )
              source = "${topology.controllerAddress "alfrost"}/128"
              overlay_in = f"-i ${interface} -s {source}"
              for address, rules in [
                  ("${gatewayLan6}", [f"INPUT {overlay_in} -d ${gatewayLan6}/128 -p tcp --dport 8080"]),
                  ("${lanProbe}", [
                      f"FORWARD {overlay_in} -o probe0 -d ${lanProbe}/128 -p tcp --dport 8080",
                      f"FORWARD -i probe0 -o ${interface} -s ${lanProbe}/128 -d {source} -p tcp --sport 8080",
                  ]),
              ]:
                  probe = f"curl -gfsS --max-time 2 'http://[{address}]:8080/' | grep -Fx reachable"
                  servitor.wait_until_succeeds(probe, timeout=WAIT)
                  alfrost.succeed(f"ip -6 route add {address}/128 dev ${interface} src ${topology.controllerAddress "alfrost"}")
                  alfrost.fail(probe)
                  with open_overlay(servitor, *rules):
                      alfrost.wait_until_succeeds(probe, timeout=WAIT)

          with subtest("Tunnel watchdog rotates the listen port only when every handshake is stale"):
              # Gateway-only: the controller (VPS) roles must not carry it.
              for machine in (alfrost, cypramundi):
                  machine.fail("systemctl cat offsite-tunnel-watchdog.service")
                  machine.fail("systemctl cat offsite-tunnel-watchdog.timer")
              servitor.succeed("systemctl is-enabled offsite-tunnel-watchdog.timer")
              # Drive the oneshot deterministically instead of the 2 min timer.
              servitor.succeed("systemctl stop offsite-tunnel-watchdog.timer")

              def listen_port():
                  return servitor.succeed("wg show ${interface} listen-port").strip()

              # True only when every peer's last handshake is at least
              # watchdogStaleAfter seconds old (0 = never handshaked).
              all_stale = (
                  'now=$(date +%s); wg show ${interface} latest-handshakes | '
                  'awk -v now="$now" -v t=${toString watchdogStaleAfter} '
                  "'{ if ($2 != 0 && now - $2 < t) fresh = 1 } END { exit fresh }'"
              )

              wait_up("1", "1")
              assert listen_port() == "${toString gatewayPort}"
              # Fresh handshakes: the watchdog must leave the port alone.
              servitor.succeed("systemctl start offsite-tunnel-watchdog.service")
              assert listen_port() == "${toString gatewayPort}"

              # Simulate the stale NAT entry: drop the gateway's current source
              # port and its replies so no handshake can complete.
              servitor.succeed(
                  "iptables -w -I OUTPUT 1 -o wan -p udp --sport ${toString gatewayPort} -j DROP",
                  "iptables -w -I INPUT 1 -i wan -p udp --dport ${toString gatewayPort} -j DROP",
              )
              servitor.wait_until_succeeds(all_stale, timeout=240)
              servitor.succeed("systemctl start offsite-tunnel-watchdog.service")
              assert listen_port() == "${toString gatewayAltPort}"
              # Debounce: an immediate second run while still stale must not
              # rotate straight back.
              servitor.succeed("systemctl start offsite-tunnel-watchdog.service")
              assert listen_port() == "${toString gatewayAltPort}"

              # The new 5-tuple heals the tunnel; scrapes recover on the new port.
              wait_up("1", "1")
              assert listen_port() == "${toString gatewayAltPort}"
              servitor.succeed(
                  "iptables -w -D OUTPUT -o wan -p udp --sport ${toString gatewayPort} -j DROP",
                  "iptables -w -D INPUT -i wan -p udp --dport ${toString gatewayPort} -j DROP",
              )
              # Healthy again: the port is left as is (a later deploy resets it).
              servitor.succeed("systemctl start offsite-tunnel-watchdog.service")
              assert listen_port() == "${toString gatewayAltPort}"
              servitor.succeed("systemctl start offsite-tunnel-watchdog.timer")

          with subtest("Stopping the firewall brings down only the overlay and removes its rules"):
              for machine, workload, port in gated_hosts:
                  machine.succeed(
                      f"systemctl is-active --quiet {isolation_unit}",
                      f"systemctl stop {isolation_unit}",
                  )
                  check_overlay_disabled(machine, workload, port)
              wait_uplinks()
        '';
      };
    };
}
