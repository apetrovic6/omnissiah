# Exercise generated Luna scripts in a veth model, not a live Kubernetes dataplane.
{
  self,
  pkgs,
  lib,
  # Every node with its slot enabled (checks.nix), for the shaping and CPU
  # weight assertions; ryza and cerberus come from the live configuration.
  nodeHosts,
}:
let
  data = import ./_ci-slots.nix {
    nodes.luna = {
      slotsEnabled = true;
      trustedEgress = true;
    };
  };
  luna = self.nixosConfigurations.luna.extendModules {
    specialArgs = {
      ciSlots = data.hosts;
      # The rollout state: trust on, both SNAT addresses claimed.
      ciDispatcher = data.dispatcher // {
        trustedJobs = true;
      };
      ciNodes = data.nodes;
    };
  };
  guard = luna.config.systemd.services.forgejo-ephemeral-firewall;
  snat = luna.config.systemd.services.forgejo-ephemeral-snat;
  storageMac = "52:54:00:c1:fe:02";
  lanStorageMac = "52:54:00:c1:fe:03";
  # The slot's own check of its untrusted SNAT address, run before each VM.
  slotPreflight = lib.removePrefix "+" (
    lib.findFirst (lib.hasInfix "egress-address-preflight")
      (throw "microvm@luna-eph-1 has no egress address preflight")
      luna.config.systemd.services."microvm@luna-eph-1".serviceConfig.ExecStartPre
  );
  lunaSlot = luna.config.services.imperium.forgejoEphemeral.internal.slots.luna-eph-1;
  slotShapePreflight = lib.removePrefix "+" (
    lib.findFirst (lib.hasInfix "shape-preflight") (throw "microvm@luna-eph-1 has no shape preflight")
      luna.config.systemd.services."microvm@luna-eph-1".serviceConfig.ExecStartPre
  );
  # Every slot host (2026-11-30, docs/manual.md "Lessons from the luna canary"):
  # forgejo.slice, the slot slices' parent, has CPUWeight 20 against
  # kubepods/system at the cgroup root; each tap-up shapes its tap at the
  # class rate (large 30, std 20 MB/s) and the VM's root preflight checks it;
  # a node slot's slice caps writes to the image disk at its configured rate
  # (checked by a second preflight; none on Ryza). Node images are O_DIRECT.
  # Hosts without slots (cerberus, the dispatcher) get no forgejo.slice.
  slotHosts = nodeHosts // {
    ryza = self.nixosConfigurations.ryza.config;
  };
  classRates = {
    large = 30;
    std = 20;
  };
  shapingProblems =
    lib.concatLists (
      lib.mapAttrsToList (
        host: cfg:
        let
          internal = cfg.services.imperium.forgejoEphemeral.internal;
          inventory = cfg.services.imperium.forgejoEphemeral.inventory.${host};
        in
        lib.optional (
          (cfg.systemd.slices.forgejo.sliceConfig.CPUWeight or null) != 20
        ) "${host}: forgejo.slice CPUWeight is not 20"
        ++ lib.optional (internal.slots == { }) "${host}: no slots"
        ++ lib.concatLists (
          lib.mapAttrsToList (
            slot: data:
            let
              spec = inventory.slots.${slot};
              rate = classRates.${spec.class};
              node = host != "ryza";
              write = if node then spec.nodeWriteMBps or 40 else null;
              ioLimit = cfg.systemd.slices.${slice}.sliceConfig.IOWriteBandwidthMax or null;
              guest = cfg.microvm.vms.${slot}.config.config;
              dirtyLimits = {
                "vm.dirty_background_bytes" = 67108864;
                "vm.dirty_bytes" = 268435456;
              };
              preflights = cfg.systemd.services."microvm@${slot}".serviceConfig.ExecStartPre;
              slice = "forgejo-ephemeral${lib.optionalString (spec.index != 1) (toString spec.index)}";
              tapUp = cfg.microvm.vms.${slot}.config.config.microvm.binScripts.tap-up;
            in
            lib.optional (
              data.netMBps != rate
            ) "${slot}: netMBps ${toString data.netMBps}, want ${toString rate}"
            ++ lib.optional (
              !lib.hasInfix (builtins.unsafeDiscardStringContext "${data.shapeTap} ${data.tap} ${toString rate}\n") (
                builtins.unsafeDiscardStringContext tapUp
              )
            ) "${slot}: tap-up does not shape ${data.tap} at ${toString rate} MB/s"
            ++ lib.optional (
              !builtins.elem "+${data.shapePreflight}"
                cfg.systemd.services."microvm@${slot}".serviceConfig.ExecStartPre
            ) "${slot}: the VM has no shape preflight"
            ++ lib.optional (
              cfg.systemd.slices.${slice}.sliceConfig.CPUQuota != "200%"
            ) "${slot}: ${slice} CPUQuota changed"
            ++
              lib.optional
                (
                  data.writeMBps != write
                  || ioLimit != (if node then "${cfg.microvm.stateDir} ${toString (write * 1000000)}" else null)
                )
                "${slot}: ${slice} must ${
                  if node then
                    "cap writes under ${cfg.microvm.stateDir} at ${toString write} MB/s"
                  else
                    "not cap writes"
                }"
            ++ lib.optional (
              builtins.elem "+${data.ioPreflight}" preflights != node
            ) "${slot}: the VM must have the io preflight on a node and not on Ryza"
            ++ lib.optional (
              builtins.intersectAttrs dirtyLimits guest.boot.kernel.sysctl
              != lib.optionalAttrs (slot == "terra-eph-1") dirtyLimits
            ) "${slot}: guest dirty writeback limits must be set only on terra-eph-1"
            ++ lib.optional (
              map (volume: volume.direct) guest.microvm.volumes != [
                node
                node
              ]
            ) "${slot}: images must be O_DIRECT on the nodes and buffered on Ryza"
          ) internal.slots
        )
      ) slotHosts
    )
    ++ lib.optional (
      self.nixosConfigurations.cerberus.config.systemd.slices ? forgejo
    ) "cerberus (no slots) declares forgejo.slice";
  # Take only the script options, not ExecStart or the production system closure.
  serviceCommands = [
    (pkgs.writeShellScriptBin "shape-tap" "exec ${lunaSlot.shapeTap} \"$@\"")
    (pkgs.writeShellScriptBin "shape-check" "exec ${lunaSlot.shapeCheck} \"$@\"")
    (pkgs.writeShellScriptBin "slot-shape-preflight" "exec ${slotShapePreflight}")
    (pkgs.writeShellScriptBin "guard-start" guard.script)
    (pkgs.writeShellScriptBin "guard-reload" guard.reload)
    (pkgs.writeShellScriptBin "guard-stop" guard.preStop)
    (pkgs.writeShellScriptBin "snat-start" snat.script)
    (pkgs.writeShellScriptBin "snat-stop" snat.preStop)
    (pkgs.writeShellScriptBin "slot-preflight" "exec ${slotPreflight}")
    # The probe all three use (the trusted egress start included).
    (import ./_address-probe.nix {
      inherit lib;
      inherit (luna) pkgs;
    })
  ];
  socketFixture = pkgs.writeText "firewall-fixture.py" ''
    import selectors
    import socket
    import sys
    from pathlib import Path

    action, *args = sys.argv[1:]
    if action == "probe":
        address, port = args
        try:
            conn = socket.create_connection((address, int(port)), timeout=1)
        except TimeoutError:
            print("dropped")
        else:
            with conn:
                print(conn.makefile().readline().strip())
    else:
        marker, *bindings = args
        with selectors.DefaultSelector() as poll:
            for binding in bindings:
                address, port = binding.rsplit(",", 1)
                family = socket.AF_INET6 if ":" in address else socket.AF_INET
                listener = socket.socket(family, socket.SOCK_STREAM)
                listener.bind((address, int(port)))
                listener.listen()
                poll.register(listener, selectors.EVENT_READ)
            Path(marker).touch()
            while True:
                for key, _ in poll.select():
                    conn, remote = key.fileobj.accept()
                    with conn:
                        local, port, *_ = conn.getsockname()
                        conn.sendall(f"{remote[0]} -> {local},{port}\n".encode())
  '';
in
assert lib.assertMsg (shapingProblems == [ ]) (
  "forgejo-ephemeral-node-firewall: " + lib.concatStringsSep "; " shapingProblems
);
assert lib.assertMsg (lunaSlot.netMBps == 30) "luna-eph-1 is not a 30 MB/s large slot";
pkgs.testers.runNixOSTest {
  name = "forgejo-ephemeral-node-firewall";

  nodes.firewall = {
    networking.firewall.enable = false;
    # enp2s0 and its LAN-side peer: two virtio NICs on one QEMU hub, so
    # the storage NIC is a real (kindless) NIC on the LAN bridge.
    virtualisation.qemu.options = [
      "-netdev hubport,id=storage0,hubid=7"
      "-device virtio-net-pci,netdev=storage0,mac=${storageMac}"
      "-netdev hubport,id=storage1,hubid=7"
      "-device virtio-net-pci,netdev=storage1,mac=${lanStorageMac}"
    ];
    # Python's HTML documentation comes with its package and doesn't build here.
    documentation.doc.enable = false;
    environment.systemPackages = [
      luna.config.networking.firewall.package
      pkgs.iproute2
      pkgs.python3
      pkgs.nftables
      pkgs.iperf3
    ]
    ++ serviceCommands;
    environment.etc."firewall-fixture.py".source = socketFixture;
  };

  testScript = ''
    import json
    import re

    firewall.start()

    node = "${self.lib.hosts.luna.ip}"
    guard = "${self.lib.hosts.${data.guard}.ip}"
    snat = "${self.lib.lan.luna-eph}"
    trusted_snat = "${self.lib.lan.luna-eph-trusted}"
    cluster = "10.43.0.1"
    local_service = "10.43.0.2"
    vip = "192.168.1.251"
    pod = "10.42.1.2"
    guest = "10.99.2.2"
    gateway = "10.99.2.1"
    host6 = "fd00:1::1"
    guest6 = "fd00:1::2"
    uplink6 = "fd00:2::2"
    # These public-shaped addresses are bound only in the isolated uplink
    # namespace. No veth connects this topology to the VM's own network.
    public = "11.0.0.2"
    public_alias = "11.0.0.3"
    tap = "vm-eph-1"
    uplink = "enp1s0"
    snat_device = "dummy-ci-snat"
    ip = "${lib.getExe' pkgs.iproute2 "ip"}"
    arping = "${lib.getExe' pkgs.iputils "arping"}"
    python = "${lib.getExe pkgs.python3} /etc/firewall-fixture.py"

    def run(ns, *commands):
        return firewall.succeed(*(f"{ip} netns exec {ns} {cmd}" for cmd in commands))

    def connect(left, left_if, right, right_if):
        run(left,
            f"ip link add {left_if} type veth peer name {right_if}",
            f"ip link set {right_if} netns {right}",
        )

    def listen(ns, *bindings):
        marker = f"/run/listen-{ns}"
        addresses = " ".join(f"{address},{port}" for address, port in bindings)
        firewall.succeed(
            f"systemd-run --unit=listen-{ns} -p Type=exec "
            f"{ip} netns exec {ns} {python} listen {marker} {addresses}"
        )
        firewall.wait_until_succeeds(f"test -f {marker}")

    for ns in ("host", "slot", "lan", "pod"):
        firewall.succeed(f"ip netns add {ns}")
        run(ns, "ip link set lo up")

    connect("host", tap, "slot", "slot0")
    connect("host", uplink, "lan", "lan0")
    connect("host", "cali0", "pod", "pod0")
    run("host",
        f"ip link set {tap} address 02:00:00:00:00:01 up",
        f"ip link set {uplink} up",
        "ip link set cali0 up",
        f"ip addr add {gateway}/24 dev {tap}",
        f"ip addr add {node}/24 dev {uplink}",
        f"ip addr add 11.0.0.1/24 dev {uplink}",
        "ip addr add 10.42.1.1/24 dev cali0",
        "sysctl -w net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1",
        f"ip -6 addr add {host6}/64 dev {tap} nodad",
        f"ip -6 neigh add {guest6} lladdr 02:00:00:00:00:02 nud permanent dev {tap}",
        f"ip -6 addr add fd00:2::1/64 dev {uplink} nodad",
    )
    run("slot",
        "ip link set slot0 address 02:00:00:00:00:02 up",
        f"ip addr add {guest}/24 dev slot0",
        f"ip route add default via {gateway}",
        f"ip -6 addr add {guest6}/64 dev slot0 nodad",
        f"ip -6 neigh add {host6} lladdr 02:00:00:00:00:01 nud permanent dev slot0",
        f"ip -6 route add default via {host6}",
    )
    run("lan",
        "ip link add br-lan type bridge",
        "ip link set lan0 master br-lan up",
        "ip link set br-lan up",
        f"ip addr add {guard}/24 dev br-lan",
        f"ip addr add {public}/24 dev br-lan",
        f"ip route add 10.99.2.0/24 via {node}",
        f"ip -6 addr add {uplink6}/64 dev br-lan nodad",
        "ip -6 route add fd00:1::/64 via fd00:2::1",
    )
    run("pod",
        "ip link set pod0 up",
        f"ip addr add {pod}/24 dev pod0",
        "ip route add default via 10.42.1.1",
    )

    def uplink_addresses():
        return run("host", f"ip -4 -o addr show dev {uplink}")

    original_uplink_addresses = uplink_addresses()

    def check_no_snat_device():
        firewall.fail(f"{ip} -n host link show dev {snat_device}")
        # The SNAT unit removes its ARP table after the dummy.
        firewall.fail(f"{ip} netns exec host nft list table arp ci-snat")
        assert uplink_addresses() == original_uplink_addresses

    # Approximate kube-proxy's PREROUTING DNAT. The public-shaped alias
    # DNATs to an otherwise *allowed* destination, testing the DNAT fence
    # independently of private-address or wrong-interface drops.
    run("host", "iptables -t nat -N KUBE-SERVICES",
        "iptables -t nat -A PREROUTING -j KUBE-SERVICES")
    services = ((cluster, pod), (vip, pod), (local_service, node), (public_alias, public))
    for address, backend in services:
        run("host", f"iptables -t nat -A KUBE-SERVICES -d {address} -p tcp --dport 443 "
            f"-j DNAT --to-destination {backend}")

    listen("host", (node, 2379), (node, 10250), (node, 443), (host6, 443))
    listen("slot", (guest, 443), (guest6, 443))
    listen("lan", (guard, 443), (public, 443), (public, 80), (uplink6, 443))
    listen("pod", (pod, 443))

    # Model a Calico chain returning a terminal ACCEPT, even ahead of the
    # guard's filter hooks. Insert these before start, then promote them to
    # the head after start/reload to reproduce a later rule reconciliation.
    def place_accepts(create=False):
        for cmd in ("iptables", "ip6tables"):
            for hook, direction in (("INPUT", "-i"), ("OUTPUT", "-o"),
                                    ("FORWARD", "-i"), ("FORWARD", "-o")):
                chain = f"cali-{hook}-{direction[-1]}"
                rule = f"{hook} {direction} {tap} -j {chain}"
                if create:
                    run("host", f"{cmd} -N {chain}", f"{cmd} -A {chain} -j ACCEPT")
                else:
                    run("host", f"{cmd} -D {rule}")
                run("host", f"{cmd} -I {rule}")

    def probe(ns, address, port, expected):
        got = run(ns, f"{python} probe {address} {port}").strip()
        assert got == expected, f"{ns} -> {address},{port}: expected {expected!r}, got {got!r}"

    # ns, target, port, observed source and listener address absent the guard.
    denied = [
        ("slot", cluster, 443, guest, pod),  # PREROUTING DNAT -> FORWARD
        ("slot", vip, 443, guest, pod),
        ("slot", local_service, 443, guest, node),  # PREROUTING DNAT -> INPUT
        ("slot", pod, 443, guest, pod),
        ("slot", node, 2379, guest, node),  # INPUT (etcd, kubelet)
        ("slot", node, 10250, guest, node),
        ("host", guest, 443, gateway, guest),  # OUTPUT to tap
        ("lan", guest, 443, guard, guest),  # unsolicited FORWARD to tap
        ("slot", public_alias, 443, guest, public),
        ("slot", public, 80, guest, public),
        ("slot", host6, 443, guest6, host6),
        ("host", guest6, 443, host6, guest6),
        ("slot", uplink6, 443, guest6, uplink6),
        ("lan", guest6, 443, uplink6, guest6),
    ]

    def check_egress(source):
        # Both HTTPS controls must complete the handshake and receive a reply.
        for target in (guard, public):
            probe("slot", target, 443, f"{source} -> {target},443")

    def exercise(active):
        for ns, target, port, source, listener in denied:
            expected = "dropped" if active else f"{source} -> {listener},{port}"
            probe(ns, target, port, expected)
        check_egress(snat if active else guest)

    place_accepts(create=True)
    with subtest("Without the guard, listeners and translated paths work"):
        exercise(active=False)
    with subtest("LAN duplicate prevents SNAT address setup"):
        run("lan", f"ip addr add {snat}/32 dev br-lan")
        try:
            status, output = firewall.execute(f"{ip} netns exec host snat-start 2>&1")
            assert status != 0 and f"duplicate-address probe for {snat} on {uplink} failed" in output, output
            check_no_snat_device()
        finally:
            run("lan", f"ip addr del {snat}/32 dev br-lan")

    def mac(ns, device):
        (link,) = json.loads(run(ns, f"ip -j link show dev {device}"))
        return link["address"]

    def lan_neighbour(address):
        entries = json.loads(run("lan", f"ip -j neigh show {address} dev br-lan"))
        return entries[0].get("lladdr") if entries else None

    def arp_table():
        return firewall.execute(f"{ip} netns exec host nft list table arp ci-snat")

    # Luna's enp2s0 (Longhorn) is a physical NIC on enp1s0's L2 and, with
    # the default arp_ignore = 0, answers ARP for every local address, the
    # dummy's /32s included. Here: a virtio NIC (no link kind, as on the
    # node) joined to the LAN bridge through a QEMU hub. Down unless a
    # subtest needs it.
    storage = "enp2s0"
    storage_mac = "${storageMac}"
    def root_link(address):
        (link,) = [link for link in json.loads(firewall.succeed("ip -j link show"))
                   if link.get("address") == address]
        return link["ifname"]
    storage_nic, lan_nic = root_link(storage_mac), root_link("${lanStorageMac}")
    firewall.succeed(
        f"ip link set {storage_nic} netns host",
        f"ip link set {lan_nic} netns lan",
    )
    run("host", f"ip link set {storage_nic} name {storage}", f"ip addr add 10.77.0.1/24 dev {storage}")
    run("lan", f"ip link set {lan_nic} name lan1", "ip link set lan1 master br-lan up")
    lan_mac = mac("lan", "br-lan")
    uplink_mac = mac("host", uplink)

    with subtest("The node's own second NIC answering ARP does not block SNAT"):
        run("host", f"ip link set {storage} up")
        # The dummy and its /32s without the ARP table, as an unclean stop
        # of the previous unit left them.
        run("host",
            f"ip link add {snat_device} type dummy",
            f"ip link set {snat_device} up",
            f"ip addr add {snat}/32 dev {snat_device}",
            f"ip addr add {trusted_snat}/32 dev {snat_device}",
        )
        # The incident: plain DAD sees enp2s0 and calls it a conflict.
        status, output = firewall.execute(f"{ip} netns exec host {arping} -D -c 2 -w 3 -I {uplink} {snat}")
        assert status == 1 and f"[{storage_mac.upper()}]" in output, output
        output = run("host", "snat-start 2>&1")
        assert f"reply from this host's own {storage} ({storage_mac}), ARP flux" in output, output
        assert "address free" in output, output
        # With the table in, enp2s0 no longer answers for either /32.
        for address in (snat, trusted_snat):
            run("host", f"{arping} -D -c 2 -w 3 -I {uplink} {address}")
        output = run("host", "slot-preflight 2>&1", f"ci-address-probe {uplink} {trusted_snat} 2>&1")
        assert "ARP flux" not in output, output
    with subtest("A LAN holder still wins over the node's own answers"):
        # Back to a dummy without the table, so enp2s0 answers again.
        run("host", "snat-stop")
        assert arp_table()[0] != 0
        run("host",
            f"ip link add {snat_device} type dummy",
            f"ip link set {snat_device} up",
            f"ip addr add {snat}/32 dev {snat_device}",
            f"ip addr add {trusted_snat}/32 dev {snat_device}",
        )
        # Delay only the holder's replies (frames the lan stack sends, not
        # bridged ones), so enp2s0's reply ends the RFC 5227 probe first
        # and only the second, exhaustive probe can see the holder.
        run("lan",
            "tc qdisc add dev br-lan root netem delay 500ms",
            f"ip addr add {snat}/32 dev br-lan",
        )
        try:
            status, output = firewall.execute(f"{ip} netns exec host snat-start 2>&1")
            assert status != 0 and f"duplicate-address probe for {snat} on {uplink} failed" in output, output
            assert f"reply from this host's own {storage} ({storage_mac}), ARP flux; probing for other replies" in output, output
            assert f"reply from foreign {lan_mac}; conflict" in output, output
            status, output = firewall.execute(f"{ip} netns exec host slot-preflight 2>&1")
            assert status != 0 and f"untrusted SNAT address {snat} missing from {snat_device} or failed duplicate-address probe on {uplink}" in output, output
            status, output = firewall.execute(f"{ip} netns exec host ci-address-probe {uplink} {snat} 2>&1")
            assert status == 1, output
            # The other address stays free: only the held one is refused.
            run("host", f"ci-address-probe {uplink} {trusted_snat}")
        finally:
            run("lan",
                f"ip addr del {snat}/32 dev br-lan",
                "tc qdisc del dev br-lan root",
            )
    # Cleanup only: back to the plain topology for the guard subtests.
    # The H1 subtest sets the stale entry it needs itself.
    run("host", "snat-stop", f"ip link set {storage} down")
    run("lan", "ip neigh flush all")
    check_no_snat_device()
    with subtest("SNAT setup binds both /32s to the dummy and answers ARP on enp1s0"):
        output = run("host", "snat-start 2>&1")
        assert uplink_addresses() == original_uplink_addresses
        (device,) = json.loads(run("host", f"ip -d -j -4 addr show dev {snat_device}"))
        assert device["linkinfo"]["info_kind"] == "dummy"
        assert {(addr["local"], addr["prefixlen"]) for addr in device["addr_info"]} == {
            (snat, 32), (trusted_snat, 32),
        }
        for address in (snat, trusted_snat):
            assert f"CI SNAT: announced {address} on {uplink} (gratuitous ARP)" in output, output
        assert arp_table()[0] == 0
        # L-a: the slot preflight passes only while the ARP table is there.
        run("host", "slot-preflight")
        run("host", "nft delete table arp ci-snat")
        status, output = firewall.execute(f"{ip} netns exec host slot-preflight 2>&1")
        assert status != 0 and f"ARP table 'arp ci-snat' for {snat} is missing" in output, output
        # snat-start puts it back (the dummy is still there, enp2s0 is down).
        run("host", "snat-start", "slot-preflight")
        run("lan", f"{arping} -c 1 -w 3 -I br-lan -s {guard} {snat}")
    with subtest("Start isolates the slot even after competing filter verdicts move ahead"):
        run("host", "guard-start")
        check_egress(snat)
        place_accepts()
        exercise(active=True)
    with subtest("Reload keeps isolation and permits SNATed connections"):
        run("host", "guard-reload")
        place_accepts()
        exercise(active=True)

    # The slot's inbound chain in mangle (the first to drop): (ACCEPT, DROP) packets.
    (inbound,) = [line.split()[-1] for line in run("host", "iptables -t mangle -S FORWARD").splitlines()
                  if f"-o {tap} -j " in line]
    def inbound_counters():
        rows = [line.split() for line in run("host", f"iptables -t mangle -L {inbound} -v -n -x").splitlines()[2:]]
        (accept,) = [int(row[0]) for row in rows if row[2] == "ACCEPT"]
        (drop,) = [int(row[0]) for row in rows if row[2] == "DROP"]
        return accept, drop

    with subtest("H1: return traffic to the SNAT address follows enp1s0, not enp2s0"):
        run("host", f"ip link set {storage} up")
        # Negative control, without the ARP table: the router learned the
        # /32 on enp2s0's MAC (from its flux replies), so the replies to the
        # slot arrive on enp2s0 and the slot's inbound chain drops them.
        run("host", "nft delete table arp ci-snat")
        run("lan", f"ip neigh replace {snat} lladdr {storage_mac} dev br-lan nud stale")
        accept, drop = inbound_counters()
        probe("slot", guard, 443, "dropped")
        after = inbound_counters()
        assert after[0] == accept and after[1] > drop, (accept, drop, after)
        print(f"H1 negative control: inbound (ACCEPT, DROP) {(accept, drop)} -> {after}; LAN neighbour {snat} -> {lan_neighbour(snat)} (enp2s0 {storage_mac})")
        assert lan_neighbour(snat) == storage_mac
        # The SNAT unit installs the table, then announces both /32s on
        # enp1s0: the router's cached enp2s0 entry moves to the uplink.
        output = run("host", "snat-start 2>&1")
        assert f"CI SNAT: announced {snat} on {uplink}" in output, output
        assert lan_neighbour(snat) == uplink_mac, lan_neighbour(snat)
        accept, drop = inbound_counters()
        check_egress(snat)
        after = inbound_counters()
        assert after[0] > accept and after[1] == drop, (accept, drop, after)
        print(f"H1 with table: inbound (ACCEPT, DROP) {(accept, drop)} -> {after}; LAN neighbour {snat} -> {lan_neighbour(snat)} (enp1s0 {uplink_mac})")
        # A fresh resolution sees only the uplink for either /32, because
        # the table drops enp2s0's answers.
        for address in (snat, trusted_snat):
            run("lan", f"ip neigh flush to {address} dev br-lan")
            output = run("lan", f"{arping} -c 3 -w 4 -I br-lan -s {guard} {address}")
            assert f"[{uplink_mac.upper()}]" in output and storage_mac.upper() not in output, output
        status, table = arp_table()
        assert status == 0 and re.search(r"counter packets [1-9]", table), table
        print(f"H1 ci-snat table: {table.strip()}")
        check_egress(snat)
    # Cleanup only, after the assertions.
    run("host", f"ip link set {storage} down")
    run("lan", "ip neigh flush all")

    # The slot's traffic limits (tap-up's ci-shape-tap): tbf on the tap's
    # egress (downloads), a police on its ingress (uploads), both through
    # the guard and SNAT. Measured at a low rate and at luna's class rate
    # (${toString lunaSlot.netMBps} MB/s); the lower bound catches a police burst too small for
    # TCP (at 10 ms of burst a 4 MB/s police passed 0.69 MB/s here).
    test_rate = 4
    class_rate = ${toString lunaSlot.netMBps}
    iperf_host = "11.0.0.4"
    iperf3 = "${lib.getExe pkgs.iperf3}"

    def throughput(reverse):
        flags = " -R" if reverse else ""
        out = run("slot", f"{iperf3} -c {iperf_host} -p 443 -t 4 -O 1 -J{flags}")
        return json.loads(out)["end"]["sum_received"]["bits_per_second"] / 8e6

    with subtest("Shaping caps both directions on the tap and leaves the guard as it was"):
        run("lan", f"ip addr add {iperf_host}/24 dev br-lan")
        firewall.succeed(f"systemd-run --unit=iperf-lan {ip} netns exec lan {iperf3} -s -B {iperf_host} -p 443")
        firewall.wait_until_succeeds(f"{ip} netns exec lan ss -ltnH | grep -qF {iperf_host}:443")
        # Negative control: unshaped, both ways clear twice the class rate,
        # so the upper bounds below can fail.
        for reverse in (False, True):
            got = throughput(reverse)
            print(f"unshaped {'download' if reverse else 'upload'}: {got:.1f} MB/s")
            assert got > 2 * class_rate, got
        for rate in (test_rate, class_rate):
            run("host", f"shape-tap {tap} {rate}")
            for reverse in (False, True):
                got = throughput(reverse)
                print(f"shaped at {rate} MB/s, {'download' if reverse else 'upload'}: {got:.2f} MB/s")
                assert 0.5 * rate <= got <= 1.15 * rate, (rate, reverse, got)
        # Every guard verdict is unchanged with the qdiscs in place.
        exercise(active=True)
        # Shaped at the class rate, a check for another rate refuses.
        status, output = firewall.execute(f"{ip} netns exec host shape-check {tap} {test_rate} 2>&1")
        assert status != 0 and f"traffic shaping missing on {tap}" in output, output
        # tc prints 1000 Mbit as "1Gbit"; the check compares bytes (review m1).
        run("host", f"shape-tap {tap} 125", f"shape-check {tap} 125")
        # The class rate, as tap-up applies it; re-running replaces both limits.
        run("host", f"shape-tap {tap} {class_rate}", f"shape-tap {tap} {class_rate}", "slot-shape-preflight")
        output = run("host", f"tc qdisc show dev {tap}", f"tc filter show dev {tap} ingress")
        print(output)
        assert output.count("police") == 1, output
        for missing in ("root", "ingress"):
            run("host", f"tc qdisc del dev {tap} {missing}")
            status, output = firewall.execute(f"{ip} netns exec host slot-shape-preflight 2>&1")
            assert status != 0 and f"refusing to boot without the {class_rate} MB/s limits on {tap}" in output, output
            run("host", f"shape-tap {tap} {class_rate}", "slot-shape-preflight")
        check_egress(snat)
    # Cleanup only.
    firewall.succeed("systemctl stop iperf-lan")
    run("lan", f"ip addr del {iperf_host}/24 dev br-lan")
    run("host", f"tc qdisc del dev {tap} root", f"tc qdisc del dev {tap} ingress")
    with subtest("Stop removes the guard without touching kube-proxy or Calico rules"):
        run("host", "guard-stop")
        exercise(active=False)
    with subtest("Stopping SNAT removes its dummy without changing enp1s0"):
        run("host", "snat-stop")
        check_no_snat_device()
  '';
}
