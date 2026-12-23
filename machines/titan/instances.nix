let
  ryzaMemory = import ../../modules/taghmata/_tofunix/_ryza-memory.nix;
  inherit (import ../../modules/cartographa/_chart.nix) hosts;
in
{
  services.imperium.incus = {
    enable = true;
    instances = {
      ryza = {
        description = "CI microVM host, Hermes, Blocky, and Renovate";
        cpu = 8;
        memory = "${toString ryzaMemory}GiB";
        mac = hosts.ryza.mac;
        nesting = true;
        autostart = {
          priority = 90;
          delay = 5;
        };
        # Discard is paced inside the guest (machines/ryza/discard.nix).
        disks.root.size = "350GiB";
      };

      mars = {
        description = "RKE2 control plane and etcd member";
        cpu = 4;
        memory = "8192MiB";
        mac = hosts.mars.mac;
        watchdog = true;
        autostart = {
          priority = 80;
          delay = 5;
        };
        # Install into this empty UEFI disk; do not copy the old etcd state.
        disks.root.size = "128GiB";
      };

      lucius = {
        description = "RKE2 worker for VictoriaMetrics, VictoriaLogs, and Glance";
        cpu = 6;
        memory = "10GiB";
        mac = hosts.lucius.mac;
        # No second NIC yet: the Lucius Longhorn companion (net1, MAC
        # bc:24:11:5a:6e:13) is deferred to its own window. An unused NIC on
        # br0 would come up in the guest and answer ARP for lucius's address
        # (luna's enp2s0 problem). Add it then, live, with
        # `incus config device add` plus `extraNics.eth1` here.
        watchdog = true;
        autostart = {
          priority = 70;
          delay = 5;
        };
        # Copy the pve2 disk limits from manufactorum.nix (HOM-50, HOM-137).
        disks = {
          root = {
            size = "100GiB";
            ioLimits = {
              readMib = 150;
              readIops = 1500;
              writeMib = 40;
              writeBurstMib = 80;
              writeIops = 400;
              writeBurstIops = 800;
            };
          };
          vmdata = {
            size = "60GiB";
            zfsReserveSpace = true;
            ioLimits = {
              readMib = 100;
              readIops = 1000;
              writeMib = 20;
              writeIops = 200;
            };
          };
          vldata = {
            size = "40GiB";
            zfsReserveSpace = true;
            ioLimits = {
              readMib = 50;
              readIops = 500;
              writeMib = 10;
              writeIops = 100;
            };
          };
        };
      };

      stygies = {
        description = "OpenRig microVM host and development VM";
        cpu = 6;
        memory = "16GiB";
        mac = hosts.stygies.mac;
        nesting = true;
        autostart.priority = 60;
        disks.root.size = "250GiB";
      };
    };
  };
}
