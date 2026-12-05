# What the bare-metal taghmata machines (terra, luna, sol) have in common as
# hosts, apart from their cluster roles (stc/taghmata.nix): the static address
# on the LAN NIC and the large CI slot they each carry.
#
# A machine sets only what differs, in machines/<name>/configuration.nix.
{ self, ... }: {
  flake.nixosModules.taghmata-node =
    args@{
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (config.networking) hostName;
      state = (args.ciNodes or self.lib.ciNodes).${hostName};
      slot = config.services.imperium.forgejoEphemeral;
      host = slot.inventory.${hostName};
      inherit (host) uplink;
      inherit (host.egress) interface;
      snatAddresses = builtins.filter (address: address != null) [
        slot.egressAddress
        slot.egressTrustedAddress
      ];
      ip = lib.getExe' pkgs.iproute2 "ip";
      # The slots' duplicate-address probe (forgejo-runner-ephemeral.nix):
      # luna's enp2s0 answering for the dummy's /32s is not a conflict.
      probe = lib.getExe (import ../rites/_address-probe.nix { inherit lib pkgs; });
      arping = lib.getExe' pkgs.iputils "arping";
      nft = lib.getExe pkgs.nftables;
      # ARP for the CI /32s only on the uplink. With arp_ignore = 0 (Calico
      # and Longhorn need the node as it is) luna's enp2s0 answers ARP for
      # them too; the router then sends the slots' return traffic to enp2s0,
      # where the slot's inbound chain (-i ${uplink} only) drops it. Its own
      # table in the arp family: replies and requests whose sender is a CI /32
      # leave only by the uplink. iptables-nft, Calico and firewall.service
      # never touch it. Adding then deleting the table first makes a load
      # idempotent and atomic.
      arpTable = "ci-snat";
      dropArpTable = "add table arp ${arpTable}; delete table arp ${arpTable}";
      arpRules = ''
        add table arp ${arpTable}
        delete table arp ${arpTable}
        table arp ${arpTable} {
          chain output {
            type filter hook output priority filter; policy accept;
            arp saddr ip { ${lib.concatStringsSep ", " snatAddresses} } oifname != "${uplink}" counter drop
          }
        }
      '';
      uplinkDevice = "sys-subsystem-net-devices-${uplink}.device";
      cleanup = "rke2-clean-dangling-store-links";
    in
    {
      # The address is the machine's entry in modules/cartographa/_chart.nix.
      networking.interfaces.enp1s0 = {
        useDHCP = false;
        ipv4.addresses = [
          {
            address = self.lib.hosts.${hostName};
            prefixLength = 24;
          }
        ];
      };
      # The Intel I226-V (igc) on luna, sol and terra hangs its TX queues under
      # heavy TX (NETDEV WATCHDOG → Reset adapter → 4 s carrier loss), which
      # moves the MetalLB VIP and cuts every connection through the node
      # (HOM-60; 2026-12-04 16:08 luna, 18:09 sol). With TSO and GSO off, no
      # hang in the following ~16 h of CI load. A oneshot with ethtool rather
      # than a .link file: a .link matching this NIC would replace
      # 99-default.link for it, naming policy included, and could rename
      # enp1s0. The driver check keeps it to igc NICs.
      systemd.services.igc-offload-off =
        let
          nic = "enp1s0";
          device = "sys-subsystem-net-devices-${nic}.device";
        in
        {
          description = "Turn off TSO and GSO on the igc uplink (TX hang workaround)";
          wantedBy = [
            "multi-user.target"
            device
          ];
          bindsTo = [ device ];
          after = [ device ];
          path = [ pkgs.ethtool ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            driver=$(basename "$(readlink -f /sys/class/net/${nic}/device/driver)")
            if [ "$driver" != igc ]; then
              echo "${nic} uses $driver, not igc; nothing to do"
              exit 0
            fi
            ethtool -K ${nic} tso off gso off
          '';
        };

      # Deliberately no addresses on enp1s0 beyond the node's primary /24.
      # Calico first-found excludes ^dummy.*; this device has no default route
      # so k3s's default-route-interface address lookup also excludes it.
      systemd.network.networks = lib.mkIf state.slotsEnabled {
        "10-${interface}" = {
          matchConfig.Name = interface;
          linkConfig.Unmanaged = true;
        };
      };
      systemd.services.forgejo-ephemeral-snat = lib.mkIf state.slotsEnabled {
        description = "Claim the CI SNAT addresses on ${interface}";
        wantedBy = [ "multi-user.target" ];
        # network-online.target alone does not wait for the uplink here
        # (networkd wait-online off, the NICs NetworkManager-unmanaged).
        wants = [ "network-online.target" ];
        bindsTo = [ uplinkDevice ];
        after = [
          "network-online.target"
          uplinkDevice
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # Boot races (no address yet, ARP probe failing) retry rather than
          # leave the slot refusing every job until a manual restart.
          Restart = "on-failure";
          RestartSec = 10;
          OOMScoreAdjust = 1000;
        };
        script = ''
          set -eu
          for _ in $(seq 60); do
            [[ -n $(${ip} -4 -o address show dev ${uplink} scope global) ]] && break
            sleep 1
          done
          if [[ -z $(${ip} -4 -o address show dev ${uplink} scope global) ]]; then
            echo "CI SNAT: ${uplink} has no IPv4 address after 60 s" >&2
            exit 1
          fi
          # A dummy cannot perform link-layer ACD on the LAN. Probe on the
          # physical interface before binding, and require weak-host ARP.
          for dev in all ${uplink}; do
            for key in arp_ignore arp_filter; do
              if [[ $(<"/proc/sys/net/ipv4/conf/$dev/$key") != 0 ]]; then
                echo "CI SNAT needs $key=0 on $dev to answer LAN ARP for the dummy addresses" >&2
                exit 1
              fi
            done
          done
          for address in ${lib.escapeShellArgs snatAddresses}; do
            if ! ${probe} ${uplink} "$address"; then
              echo "CI SNAT refused: ARP duplicate-address probe for $address on ${uplink} failed" >&2
              exit 1
            fi
          done
          # Only this unit creates the dummy; drop a leftover of an unclean stop.
          ${ip} link delete ${interface} 2>/dev/null || true
          # From here a failure removes whatever got in: the dummy, then the table.
          unclaim() {
            ${ip} link delete ${interface} 2>/dev/null || true
            ${nft} ${lib.escapeShellArg dropArpTable}
          }
          trap unclaim EXIT
          # The ARP table goes in before the /32s exist and out after them.
          ${nft} -f - <<'NFT'
          ${arpRules}NFT
          ${ip} link add ${interface} type dummy
          ${ip} link set ${interface} up
          for address in ${lib.escapeShellArgs snatAddresses}; do
            ${ip} -4 address add "$address/32" dev ${interface}
          done
          # Neighbours that cached another NIC's MAC for a /32 take the
          # uplink's now: a gratuitous ARP overrides an existing entry.
          for address in ${lib.escapeShellArgs snatAddresses}; do
            ${arping} -q -U -c 2 -I ${uplink} "$address"
            echo "CI SNAT: announced $address on ${uplink} (gratuitous ARP)"
          done
          trap - EXIT
        '';
        preStop = ''
          if ${ip} link show dev ${interface} >/dev/null 2>&1; then
            ${ip} link delete ${interface}
          fi
          ${nft} ${lib.escapeShellArg dropArpTable}
        '';
      };

      # Job images live on the second NVMe (_node-disko.nix), not the root
      # device holding the RKE2 etcd datastore. Never fall back to the root.
      microvm.stateDir = lib.mkIf state.slotsEnabled "/mnt/storage/microvms";
      # mkIf on the whole unit: a nested one would still declare an empty unit.
      systemd.services."install-microvm-${hostName}-eph-1" = lib.mkIf state.slotsEnabled {
        unitConfig.AssertPathIsMountPoint = "/mnt/storage";
      };

      # Tmpfiles installs RKE2's links into the store (nixpkgs
      # services/cluster/rancher) but never removes those of deleted entries.
      # With the automatic GC on (back since the host runners' storeCache
      # went, HOM-32 PR 13), it collects their targets, and a single dangling
      # manifest stalls the deploy controller for every bundled chart
      # (README "Large slots on Luna, Sol and Terra"). Only removes links,
      # never touches rke2-server; the controller picks up the next pass.
      systemd.services.${cleanup} = lib.mkIf config.nix.gc.automatic {
        description = "Remove dangling RKE2 links to collected Nix store paths";
        after = [ "nix-gc.service" ];
        serviceConfig.Type = "oneshot";
        path = [ pkgs.findutils ];
        script = ''
          set -eu
          rke2=/var/lib/rancher/rke2
          for dir in "$rke2/server/manifests" "$rke2/server/static/charts" "$rke2/agent/images" "$rke2/agent/etc/containerd"; do
            [[ -d "$dir" ]] || continue
            # Print before deleting: %l reads the link.
            find -P "$dir" -xdev -mindepth 1 -type l -lname '/nix/store/*' -xtype l \
              -printf 'Removed dangling RKE2 store link: %p -> %l\n' -delete
          done
        '';
      };
      systemd.timers.${cleanup} = lib.mkIf config.nix.gc.automatic {
        description = "Remove dangling RKE2 store links after any garbage collection";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          # Also catches manual nix-collect-garbage and min-free collection.
          OnBootSec = "5min";
          OnUnitActiveSec = "15min";
        };
      };
      systemd.services.nix-gc = lib.mkIf config.nix.gc.automatic {
        unitConfig.OnSuccess = [ "${cleanup}.service" ];
      };
      # No catch-up run when the timer returns at the stage switch: a stamp
      # left from before storeCache (2026-11-03) would start a full GC of
      # weeks of CI store on the etcd root disk right away. The first,
      # chunked GC is the operator's (README step 4).
      nix.gc.persistent = lib.mkIf config.nix.gc.automatic false;
      networking.defaultGateway = {
        address = self.lib.lan.gateway;
        interface = "enp1s0";
      };
      networking.nameservers = self.lib.lan.resolvers;

      # The node's CI memory: the large slot's guest size, held back from
      # kubelet whether or not the slot is enabled, so toggling slotsEnabled
      # never changes the flag and never restarts rke2. Changing the amount
      # does; roll that out one etcd member at a time.
      services.imperium.forgejoEphemeral.nodeMemory = lib.mkDefault 4;
      assertions = [
        {
          assertion = slot.nodeMemory != null;
          message = "taghmata-node: services.imperium.forgejoEphemeral.nodeMemory must be set; kubelet's system-reserved and the node's large slot use it.";
        }
      ];

      # system-reserved is the slot's whole cap: the guest (nodeMemory) plus
      # the slice's extra GiB for QEMU and virtiofsd (its MemoryMax,
      # forgejo-runner-ephemeral.nix). It also comes off kubepods.slice's
      # memory.max, a real ceiling for the pods (taghmata/rke2/kubelet.nix).
      #
      # mkAfter pins the flag to the end of the command line. Without it the
      # position follows module import order, and moving an import would
      # change the unit and restart rke2 for nothing.
      services.rke2.extraFlags = lib.mkIf config.services.rke2.enable (
        lib.mkAfter [
          "--kubelet-arg=system-reserved=memory=${toString (slot.nodeMemory + 1)}Gi"
        ]
      );

      users.groups.media = {
        gid = 1337;
      };

      services.dbus.enable = true;
    };
}
