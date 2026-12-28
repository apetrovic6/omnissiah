# `checks.<system>.cartographa`: ./_chart.nix keeps the rules in
# ./_validate.nix (DHCP reservations, the pool, duplicate addresses and MACs,
# the target layout), and the rules still catch the mistakes they are for:
# each broken copy of the chart below must report its own message. Evaluation
# only, nothing to build.
{ lib, ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      chart = import ./_chart.nix;
      validate = import ./_validate.nix;
      leases = import ./_dhcp-leases.nix;

      # A new host at `address`, with a role and a reason for no reservation,
      # waiting in pendingRenumber, so its role's range does not matter yet.
      pendingHost =
        address: extra:
        lib.recursiveUpdate (lib.recursiveUpdate chart {
          hosts.newbox.ip = address;
          layout.roles.newbox = "kubernetes";
          lan.dhcp.unreserved.newbox = "fixture";
        }) extra
        // {
          pendingRenumber = chart.pendingRenumber ++ [ "newbox" ];
        };

      # A broken copy of the chart, and a piece of the message it must report;
      # with `only`, the one message it reports.
      broken = {
        host-in-pool = {
          chart = lib.recursiveUpdate chart { hosts.phalanx.ip = "192.168.1.160"; };
          expect = "hosts.phalanx (192.168.1.160) is inside lan.dhcp.pool";
        };
        eph-in-pool = {
          chart = lib.recursiveUpdate chart { lan.dhcp.pool = "192.168.1.150-192.168.1.240"; };
          expect = "lan.ryza-eph-trusted (192.168.1.240) is inside lan.dhcp.pool";
        };
        domain-not-a-name = {
          chart = lib.recursiveUpdate chart { lan.domain = "Omnissiah.internal."; };
          expect = "lan.domain: 'Omnissiah.internal.' is not a lowercase DNS name";
          only = true;
        };
        pool-has-gateway = {
          chart = lib.recursiveUpdate chart { lan.dhcp.pool = "192.168.1.1-192.168.1.199"; };
          expect = "includes the gateway address 192.168.1.1";
        };
        pool-backwards = {
          chart = lib.recursiveUpdate chart { lan.dhcp.pool = "192.168.1.199-192.168.1.150"; };
          expect = "lan.dhcp.pool (192.168.1.199-192.168.1.150) starts after it ends";
        };
        pool-off-lan = {
          chart = lib.recursiveUpdate chart { lan.dhcp.pool = "192.168.2.150-192.168.2.199"; };
          expect = "is not inside lan.cidr";
        };
        pool-outside-layout = {
          chart = lib.recursiveUpdate chart { lan.dhcp.pool = "192.168.1.60-192.168.1.99"; };
          expect = "lan.dhcp.pool (192.168.1.60-192.168.1.99) is outside layout.ranges.dhcp";
        };
        duplicate-mac = {
          chart = lib.recursiveUpdate chart { hosts.mars.mac = chart.hosts.ryza.mac; };
          expect = "is the MAC of more than one of hosts.mars.mac, hosts.ryza.mac";
        };
        uppercase-mac = {
          chart = lib.recursiveUpdate chart { hosts.mars.mac = "BC:24:11:0D:AA:BC"; };
          expect = "hosts.mars.mac: 'BC:24:11:0D:AA:BC' is not a lowercase MAC";
        };
        no-reservation = {
          chart = chart // {
            pendingMac = lib.remove "genetor" chart.pendingMac;
          };
          expect = "hosts.genetor (192.168.1.59) is on the LAN but has no mac, and is in neither pendingMac";
        };
        two-reservations = {
          chart = chart // {
            pendingMac = chart.pendingMac ++ [ "mars" ];
          };
          expect = "hosts.mars (192.168.1.44) is in more than one of hosts.mars.mac, pendingMac";
        };
        stale-mac = {
          chart = lib.recursiveUpdate chart { hosts.cypramundi.mac = "02:00:00:00:00:01"; };
          expect = "hosts.cypramundi.mac is set, but cypramundi is not a LAN host";
        };
        duplicate-address = {
          chart = lib.recursiveUpdate chart { hosts.sol.ip = chart.hosts.mars.ip; };
          expect = "192.168.1.44 is used by more than one of hosts.mars, hosts.sol";
        };
        eph-on-host = {
          chart = lib.recursiveUpdate chart { lan.sol-eph = chart.hosts.stygies.ip; };
          expect = "192.168.1.248 is used by more than one of hosts.stygies, lan.sol-eph";
        };
        two-access-points = {
          chart = lib.recursiveUpdate chart {
            lan.accessPoints.newbox = chart.lan.accessPoints.hallway;
          };
          expect = "192.168.1.3 is used by more than one of lan.accessPoints.hallway, lan.accessPoints.newbox";
          only = true;
        };
        access-point-outside-layout = {
          chart = lib.recursiveUpdate chart { lan.accessPoints.hallway = "192.168.1.70"; };
          expect = "lan.accessPoints.hallway (192.168.1.70) is outside layout.ranges.network";
          only = true;
        };
        not-an-alias = {
          chart = lib.recursiveUpdate chart { hosts.k8s.ip = "192.168.1.25"; };
          expect = "hostAliases.k8s: hosts.k8s (192.168.1.25) is the address of no other entry";
        };
        overlapping-ranges = {
          chart = lib.recursiveUpdate chart { layout.ranges.infra = "192.168.1.10-192.168.1.20"; };
          expect = "layout.ranges.infra (192.168.1.10-192.168.1.20) overlaps layout.ranges.kubernetes";
        };
        renumber-not-listed = {
          chart = chart // {
            pendingRenumber = lib.remove "sol" chart.pendingRenumber;
          };
          expect = "hosts.sol (192.168.1.42) is outside layout.ranges.kubernetes";
        };
        renumber-stale = {
          chart = chart // {
            pendingRenumber = chart.pendingRenumber ++ [ "titan" ];
          };
          expect = "hosts.titan (192.168.1.11) is already in layout.ranges.infra";
        };
        role-in-closed-range = {
          chart = lib.recursiveUpdate chart { layout.roles.titan = "ci"; };
          expect = "layout.roles.titan is 'ci', not one of layout.roleRanges";
        };
        no-role = {
          chart = lib.recursiveUpdate chart {
            hosts.newbox.ip = "192.168.1.70";
            lan.dhcp.unreserved.newbox = "fixture";
          };
          expect = "hosts.newbox (192.168.1.70) has no role in layout.roles";
        };
        # The .250 problem: a pending host on a MetalLB address. The reserved-
        # range rule is waived for it, so the vips.pool rule must catch it alone.
        pending-host-in-metallb = {
          chart = pendingHost "192.168.1.252" { layout.reservedExceptions.newbox = "fixture"; };
          expect = "hosts.newbox (192.168.1.252) is inside vips.pool (192.168.1.251-192.168.1.253)";
          only = true;
        };
        eph-in-metallb = {
          chart = lib.recursiveUpdate chart { lan.sol-eph = "192.168.1.253"; };
          expect = "lan.sol-eph (192.168.1.253) is inside vips.pool (192.168.1.251-192.168.1.253)";
        };
        # vips.squatted needs no rule of its own: the duplicate-address rule
        # ignores the layout.
        pending-host-on-squatted = {
          chart = pendingHost "192.168.1.250" { layout.reservedExceptions.newbox = "fixture"; };
          expect = "192.168.1.250 is used by more than one of hosts.newbox, vips.squatted";
          only = true;
        };
        pending-host-in-reserved = {
          chart = pendingHost "192.168.1.5" { };
          expect = "hosts.newbox (192.168.1.5) is in layout.ranges.network (192.168.1.2-192.168.1.9), which layout.reserved keeps free of hosts";
          only = true;
        };
        reserved-exception-stale = {
          chart = lib.recursiveUpdate chart { hosts.stygies.ip = "192.168.1.35"; } // {
            pendingRenumber = lib.remove "stygies" chart.pendingRenumber;
          };
          expect = "layout.reservedExceptions.stygies: hosts.stygies (192.168.1.35) is in none of layout.reserved";
          only = true;
        };
        flat-host = {
          chart = lib.recursiveUpdate chart { hosts.newbox = "192.168.1.70"; };
          expect = "hosts.newbox is not a record { ip; mac; }";
        };
        misspelled-mac = {
          chart = lib.recursiveUpdate chart { hosts.terra.mca = "02:00:00:00:00:01"; };
          expect = "hosts.terra has mca; a host record has only ip and mac";
          only = true;
        };
        malformed-address = {
          chart = lib.recursiveUpdate chart { hosts.mars.ip = "192.168.1.300"; };
          expect = "hosts.mars: '192.168.1.300' is not an IPv4 address";
        };
        garage-bucket-in-both = {
          chart = lib.recursiveUpdate chart {
            backup.garage.clusters.main.skipBuckets = chart.backup.garage.clusters.main.skipBuckets ++ [
              "forgejo"
            ];
          };
          expect = "backup.garage.clusters.main: buckets appear in both buckets and skipBuckets: forgejo";
          only = true;
        };
        garage-nonempty-not-copied = {
          chart = lib.recursiveUpdate chart {
            backup.garage.clusters.main.nonEmptyBuckets = chart.backup.garage.clusters.main.nonEmptyBuckets ++ [
              "zot"
            ];
          };
          expect = "backup.garage.clusters.main.nonEmptyBuckets lists buckets not in buckets: zot";
          only = true;
        };
        garage-exclude-not-copied = {
          chart = lib.recursiveUpdate chart {
            backup.garage.clusters.main.excludes.zot = [ "/tmp/**" ];
          };
          expect = "backup.garage.clusters.main.excludes lists buckets not in buckets: zot";
          only = true;
        };
        garage-duplicate-generator = {
          chart = lib.recursiveUpdate chart {
            backup.garage.clusters.backup.generatorName = chart.backup.garage.clusters.main.generatorName;
          };
          expect = "backup.garage.clusters.*.generatorName 'garage-main-offsite-ro' is shared by backup, main";
          only = true;
        };
        garage-crypt-generator-collision = {
          chart = lib.recursiveUpdate chart {
            backup.garage.clusters.main.generatorName = chart.backup.garage.cryptGenerator;
          };
          expect = "backup.garage.clusters.main.generatorName ('garage-offsite-crypt') collides with backup.garage.cryptGenerator";
          only = true;
        };
      };

      errors = validate chart;
      results = lib.mapAttrs (
        _: case:
        let
          found = validate case.chart;
        in
        {
          inherit (case) expect;
          inherit found;
          ok =
            if case.only or false then
              lib.length found == 1 && lib.hasInfix case.expect (lib.head found)
            else
              lib.any (lib.hasInfix case.expect) found;
        }
      ) broken;
      blunt = lib.filterAttrs (_: r: !r.ok) results;
      # dhcpLeases leaves pendingCutover machines out, as self.lib.hosts does.
      cutoverLeases = map (l: l.name) (leases (chart // { pendingCutover = [ "mars" ]; }));
      leasesKeepCutover =
        lib.elem "mars" cutoverLeases || !lib.elem "mars" (map (l: l.name) (leases chart));
      bullets = list: lib.concatMapStrings (line: "\n  - ${line}") list;
    in
    {
      checks.cartographa =
        if errors != [ ] then
          throw "modules/cartographa/_chart.nix breaks its rules (modules/cartographa/_validate.nix):${bullets errors}"
        else if leasesKeepCutover then
          throw "modules/cartographa/_dhcp-leases.nix: mars in pendingCutover still has a lease (${toString cutoverLeases})"
        else if blunt != { } then
          throw "modules/cartographa/_validate.nix misses mistakes it should catch:${
            lib.concatStrings (
              lib.mapAttrsToList (name: r: "\n  ${name}: expected \"${r.expect}\", got:${bullets r.found}") blunt
            )
          }"
        else
          pkgs.writeText "cartographa.json" (
            builtins.toJSON {
              inherit (import ./_cartographa.nix) dhcpLeases;
              caught = lib.attrNames results;
            }
          );
    };
}
