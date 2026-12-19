# Opt-in nested-KVM check. From the checkout on phalanx (with nested KVM enabled):
#   nix build -L --no-link .#checks.x86_64-linux.incus-reconcile-vm
# CI slots skip it: the Incus guest would require another level of KVM nesting.
{
  self,
  pkgs,
  lib,
}:
let
  guestMac = "bc:24:11:00:00:01";
  rootGiB = 2;
  rootSize = "${toString rootGiB}GiB";
  tinyvm = {
    cpu = 1;
    memory = "512MiB";
    mac = guestMac;
    watchdog = true;
    disks = {
      root = {
        size = rootSize;
        ioLimits = {
          readMib = 150;
          readIops = 1500;
          writeMib = 40;
          writeIops = 400;
          writeBurstMib = 80;
          writeBurstIops = 800;
        };
      };
      vmdata = {
        size = "1GiB";
        volume = "tinyvm-vmdata";
        zfsReserveSpace = true;
        ioLimits = {
          readMib = 100;
          readIops = 1000;
          writeMib = 20;
          writeIops = 200;
        };
      };
    };
  };
  secondvm = {
    cpu = 1;
    memory = "512MiB";
    mac = "bc:24:11:00:00:02";
    disks.root.size = rootSize;
  };

  guest = self.inputs.nixpkgs.lib.nixosSystem {
    modules = [
      (pkgs.path + "/nixos/modules/profiles/minimal.nix")
      (pkgs.path + "/nixos/modules/profiles/qemu-guest.nix")
      {
        nixpkgs = {
          inherit pkgs;
          # The boot fixture never evaluates Nixpkgs. Keeping its source tree
          # out of the image also avoids exhausting ext4's inode budget.
          flake.setFlakeRegistry = false;
          flake.setNixPath = false;
        };
        system.stateVersion = "25.11";

        boot = {
          initrd.availableKernelModules = [ "sd_mod" ];
          kernelModules = [ "i6300esb" ];
          kernelParams = [ "console=ttyS0" ];
          loader.grub = {
            enable = true;
            efiSupport = true;
            efiInstallAsRemovable = true;
            devices = [ "nodev" ];
          };
        };

        fileSystems = {
          "/" = {
            device = "/dev/disk/by-label/tinyvm-root";
            fsType = "ext4";
          };
          "/boot" = {
            device = "/dev/disk/by-label/ESP";
            fsType = "vfat";
          };
        };

        virtualisation.incus = {
          package = pkgs.incus-lts;
          agent.enable = true;
        };
        networking = {
          hostName = "tinyvm";
          useDHCP = false;
          useNetworkd = true;
          firewall.enable = false;
        };
        systemd.network.networks."10-lan" = {
          matchConfig.MACAddress = guestMac;
          address = [ "192.168.100.2/24" ];
        };
      }
    ];
  };
  # Match the target's size so the raw copy preserves both GPT headers. This
  # sparse image carries its own NixOS store, ESP and removable GRUB loader.
  tinyGuestRaw = import (pkgs.path + "/nixos/lib/make-disk-image.nix") {
    inherit pkgs lib;
    inherit (guest) config;
    name = "incus-tinyvm-raw";
    label = "tinyvm-root";
    partitionTableType = "efi";
    diskSize = rootGiB * 1024;
    bootSize = "128M";
    copyChannel = false;
  };
in
pkgs.testers.runNixOSTest {
  name = "incus-reconcile-vm";

  nodes.titan =
    { config, ... }:
    {
      imports = [
        self.nixosModules.incus-hypervisor
        self.nixosModules.node-exporter
      ];
      system.stateVersion = "25.11";

      boot = {
        supportedFilesystems = [ "zfs" ];
        zfs.forceImportRoot = false;
        kernelModules = [
          "kvm-intel"
          "kvm-amd"
        ];
        kernelParams = [
          "zfs.zfs_arc_max=536870912"
          "zfs.zfs_arc_min=67108864"
        ];
        kernel.sysctl = {
          # Incus loads br_netfilter even though this is an unmanaged bridge.
          "net.bridge.bridge-nf-call-iptables" = 0;
          "net.bridge.bridge-nf-call-ip6tables" = 0;
        };
      };
      networking = {
        hostId = "74697461";
        nftables.enable = true;
        useDHCP = false;
        useNetworkd = true;
      };
      systemd.network = {
        netdevs."20-br0".netdevConfig = {
          Name = "br0";
          Kind = "bridge";
        };
        networks = {
          "10-lan" = {
            matchConfig.Name = "eth1";
            networkConfig.Bridge = "br0";
          };
          "20-br0" = {
            matchConfig.Name = "br0";
            address = [ "192.168.100.1/24" ];
          };
        };
      };

      virtualisation = {
        cores = 4;
        memorySize = 4096;
        diskSize = 4096;
        emptyDiskImages = [ 8192 ];
        interfaces.eth1.vlan = 1;
        qemu.options = [
          "-cpu"
          "host"
        ];
        incus = {
          enable = true;
          package = pkgs.incus-lts;
          ui.enable = true;
          preseed = {
            config = {
              "core.https_address" = "127.0.0.1:8443";
              "core.metrics_address" = "127.0.0.1:8444";
              "core.metrics_authentication" = "false";
            };
            storage_pools = [
              {
                name = "default";
                driver = "zfs";
                config.source = "tank/incus";
              }
            ];
            profiles = [
              {
                name = "default";
                devices = {
                  eth0 = {
                    name = "eth0";
                    type = "nic";
                    nictype = "bridged";
                    parent = "br0";
                  };
                  root = {
                    type = "disk";
                    path = "/";
                    pool = "default";
                    size = rootSize;
                  };
                };
              }
            ];
          };
        };
      };

      systemd.services = {
        incus-test-zpool = {
          requires = [ "dev-vdb.device" ];
          after = [ "dev-vdb.device" ];
          path = [ config.boot.zfs.package ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            zpool create -o ashift=12 -O compression=lz4 -O mountpoint=none -O canmount=off tank /dev/vdb
            zfs create -o mountpoint=none tank/incus
          '';
        };
        incus = {
          requires = [ "incus-test-zpool.service" ];
          after = [ "incus-test-zpool.service" ];
          # Observe actual HTTP methods during a converged reconcile.
          serviceConfig.ExecStart = lib.mkForce "${pkgs.incus-lts}/bin/incusd --group incus-admin --debug --logfile /run/incus-api.log";
        };
      };
      # Subtests advance the oneshot explicitly or via a configuration switch.
      systemd.timers.incus-reconcile.wantedBy = lib.mkForce [ ];
      environment.systemPackages = with pkgs; [
        curl
        prometheus.cli
        qemu-utils
      ];

      services.imperium.incus = {
        enable = true;
        instances = { inherit tinyvm; };
      };
      specialisation = {
        scaleAndGrow.configuration.services.imperium.incus.instances.tinyvm = {
          cpu = lib.mkForce 2;
          memory = lib.mkForce "768MiB";
          disks.vmdata.size = lib.mkForce "2GiB";
        };
        shrinkAndUndeclare.configuration.services.imperium.incus.instances = {
          inherit secondvm;
          tinyvm = {
            mac = lib.mkForce "bc:24:11:00:00:99";
            disks = {
              vmdata.size = lib.mkForce "512MiB";
              spare = {
                size = "512MiB";
                volume = "tinyvm-spare";
              };
            };
          };
        };
        undeclare.configuration.services.imperium.incus.instances = lib.mkForce { inherit secondvm; };
      };
    };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.titan.services.imperium.nodeExporter) port textfileDirectory;
      metricsFile = "${textfileDirectory}/incus-reconcile.prom";
      inherit (nodes.titan.system.build) toplevel;
    in
    ''
      import json
      import shlex
      from datetime import timedelta

      def query(path):
          return json.loads(titan.succeed(f"incus query {shlex.quote('/1.0/' + path)}"))

      def instance(name="tinyvm"):
          return query(f"instances/{name}")

      def data_size():
          assert query("storage-pools/default/volumes/custom/tinyvm-vmdata")["content_type"] == "block"
          return int(titan.succeed("zfs get -Hp -o value volsize tank/incus/custom/default_tinyvm-vmdata"))

      def reconcile():
          titan.succeed("systemctl start incus-reconcile.service")
          metric("incus_reconcile_last_exit_status 0")

      def metric_command(line):
          return f"grep -Fx -- {shlex.quote(line)} ${metricsFile}"

      def metric(line):
          titan.succeed(metric_command(line))

      def drift(category, name="tinyvm"):
          return f'incus_reconcile_drift_info{{instance="{name}",category="{category}"}} 1'

      def expect_no_drift():
          metric('incus_reconcile_instance_drifted{instance="tinyvm"} 0')

      def switch(name):
          titan.succeed(f"${toplevel}/specialisation/{name}/bin/switch-to-configuration test")

      def guest_boot_id():
          return titan.succeed("incus exec tinyvm -- cat /proc/sys/kernel/random/boot_id").strip()

      with subtest("Nested KVM, ZFS preseed, UI and unauthenticated TLS metrics"):
          # modules-load can still be running when the test shell first connects.
          titan.wait_until_succeeds("test -c /dev/kvm", timeout=timedelta(seconds=30))
          titan.wait_for_unit("incus-preseed.service")
          titan.wait_until_succeeds(metric_command("incus_reconcile_last_exit_status 0"), timeout=timedelta(minutes=2))
          pool = query("storage-pools/default")
          assert pool["driver"] == "zfs" and pool["config"]["source"] == "tank/incus", pool
          titan.succeed("curl -kfLsS https://127.0.0.1:8443/ui/ | grep -F '<title>Incus UI</title>'")
          titan.succeed("curl -kfsS https://127.0.0.1:8444/1.0/metrics | grep -E '^incus_storage_pool_size_bytes[{].*pool=\"default\"'")

      with subtest("Declarative creation converges without a second mutating API request"):
          live = instance()
          assert (live["type"], live["status"], live["config"]["user.managed-by"]) == ("virtual-machine", "Stopped", "nix"), live
          root = live["devices"]["root"]
          assert (root["limits.read"], root["limits.write"], root["limits.write.burst"]) == ("150MiB,1500iops", "40MiB,400iops", "80MiB,800iops"), root
          volume = query("storage-pools/default/volumes/custom/tinyvm-vmdata")
          assert volume["config"]["zfs.reserve_space"] == "true", volume
          assert data_size() == 1 << 30

          offset = int(titan.succeed("wc -c < /run/incus-api.log"))
          reconcile()
          api_log = titan.succeed(f"tail -c +{offset + 1} /run/incus-api.log")
          requests = [line for line in api_log.splitlines() if 'msg="Handling API request"' in line]
          assert requests and all("method=GET " in line for line in requests), api_log
          expect_no_drift()
          titan.succeed("promtool check metrics < ${metricsFile}")
          titan.wait_until_succeeds("curl -fsS http://127.0.0.1:${toString port}/metrics | grep -Fx 'incus_reconcile_instance_drifted{instance=\"tinyvm\"} 0'")

      with subtest("Raw zvol import boots via OVMF, with stable SCSI names and a hardware watchdog"):
          zvol = "tank/incus/virtual-machines/tinyvm.block"
          device = f"/dev/zvol/{zvol}"
          titan.succeed(f"test $(zfs get -H -o value volmode {zvol}) = none")
          titan.succeed(f"zfs set volmode=dev {zvol}")
          titan.wait_until_succeeds(f"test -b {device}")
          titan.succeed(f"qemu-img convert -n -f raw -O raw ${tinyGuestRaw}/nixos.img {device}")
          titan.succeed(f"zfs set volmode=none {zvol}")
          titan.wait_until_fails(f"test -b {device}")
          titan.succeed("incus start tinyvm")
          titan.wait_until_succeeds("timeout 10 incus exec tinyvm -- true", timeout=timedelta(minutes=3))
          titan.succeed(
              "incus exec tinyvm -- udevadm settle",
              "incus exec tinyvm -- test -b /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_incus_root",
              "incus exec tinyvm -- test -b /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_incus_vmdata",
              "incus exec tinyvm -- test -d /sys/firmware/efi",
              "incus exec tinyvm -- test -c /dev/watchdog0",
              "incus exec tinyvm -- grep -i i6300esb /sys/class/watchdog/watchdog0/identity",
          )
          titan.wait_until_succeeds("ping -c 1 -W 1 192.168.100.2")
          boot_id = guest_boot_id()

      with subtest("I/O limits change live while boot configuration is report-only"):
          # Keep the perturbed sustained limit below the existing burst limit.
          titan.succeed(
              "incus config device set tinyvm root limits.write=30MiB,300iops",
              "incus config set tinyvm boot.autostart.priority=12",
          )
          reconcile()
          live = instance()
          assert live["devices"]["root"]["limits.write"] == "40MiB,400iops", live
          assert live["config"]["boot.autostart.priority"] == "12", live
          assert live["status"] == "Running" and guest_boot_id() == boot_id
          metric('incus_reconcile_instance_drifted{instance="tinyvm"} 1')
          metric(drift("boot"))
          titan.succeed("incus config set tinyvm boot.autostart.priority=50")
          reconcile()
          expect_no_drift()

      with subtest("Grow an attached ZFS volume live; vCPU and RAM increases apply at the guest's next reboot"):
          switch("scaleAndGrow")
          titan.wait_until_succeeds(metric_command(drift("cpu_memory_pending_restart")), timeout=timedelta(minutes=1))
          metric("incus_reconcile_last_exit_status 0")
          assert data_size() == 2 << 30
          live = instance()
          assert (live["config"]["limits.cpu"], live["config"]["limits.memory"]) == ("2", "768MiB"), live
          assert live["config"]["user.nix.limits-pending-run"], live
          assert live["status"] == "Running" and guest_boot_id() == boot_id
          # Same QEMU run: still pending.
          reconcile()
          metric(drift("cpu_memory_pending_restart"))

          # A reboot from inside the guest makes Incus start a new QEMU process.
          titan.succeed("incus exec tinyvm -- systemctl reboot || true")
          # A failed exec during the reboot must not count as a new boot.
          titan.wait_until_succeeds(
              "b=$(timeout 10 incus exec tinyvm -- cat /proc/sys/kernel/random/boot_id)"
              + f' && [ -n "$b" ] && [ "$b" != {boot_id} ]',
              timeout=timedelta(minutes=3),
          )
          titan.succeed("test $(incus exec tinyvm -- nproc) = 2")
          reconcile()
          live = instance()
          assert "user.nix.limits-pending-run" not in live["config"], live
          assert live["status"] == "Running", live
          expect_no_drift()

          titan.succeed("incus stop tinyvm --timeout 60")
          reconcile()
          assert instance()["status"] == "Stopped"
          expect_no_drift()

      with subtest("Unmanaged and orphaned instances are left untouched"):
          titan.succeed(
              "incus init --empty --vm manual-scratch",
              "incus init --empty --vm orphan-nix -c user.managed-by=nix",
          )
          manual = instance("manual-scratch")
          orphan = instance("orphan-nix")
          reconcile()
          assert instance("manual-scratch") == manual
          assert instance("orphan-nix") == orphan
          metric("incus_reconcile_unmanaged_instances 1")
          metric(drift("undeclared_instance", "orphan-nix"))

      with subtest("Shrink, MAC and device changes are report-only; undeclaring never deletes"):
          switch("shrinkAndUndeclare")
          reconcile()
          assert data_size() == 2 << 30
          live = instance()
          assert live["devices"]["eth0"]["hwaddr"] == "${guestMac}", live
          assert "spare" not in live["devices"], live
          volumes = query("storage-pools/default/volumes/custom?recursion=1")
          assert {volume["name"] for volume in volumes} == {"tinyvm-vmdata"}, volumes
          assert instance("secondvm")["config"]["user.managed-by"] == "nix"
          metric(drift("disk_shrink"))
          metric(drift("mac"))
          metric(drift("devices"))

          switch("undeclare")
          reconcile()
          assert instance() == live
          assert data_size() == 2 << 30
          metric(drift("undeclared_instance"))
    '';
}
