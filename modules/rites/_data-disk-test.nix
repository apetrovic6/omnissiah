# checks.data-disk: ./_data-disk.nix in a VM (HOM-210). A drive with another
# system on it doesn't stop the boot; the formatter refuses everything it should,
# then formats; after a restart /data is unlocked and mounted.
{ pkgs }:
let
  serial = "TESTDATA1";
  key = pkgs.writeText "data-key" "0123456789abcdef0123456789abcdef0123456789abcdef";
  module = import ./_data-disk.nix {
    device = "/dev/disk/by-id/virtio-${serial}";
    inherit serial;
    user = "alice";
    folders = [
      "games"
      "models"
    ];
    rootFolders = [
      "vm"
      "ci"
    ];
    homeFolders = {
      ".cache/deep/go" = "cache/go";
      ".cargo" = "cache/cargo";
    };
    keyFile = "${key}";
  };
  second = import ./_data-disk.nix {
    name = "bulk";
    device = "/dev/disk/by-id/virtio-TESTBULK1";
    serial = "TESTBULK1";
    user = "alice";
    folders = [ "archive" ];
    parkHeads = false;
    keyFile = "${key}";
  };
in
pkgs.testers.runNixOSTest {
  name = "data-disk";
  nodes.machine =
    { config, lib, ... }:
    {
      imports = [
        module
        second
      ];
      users.users.alice.isNormalUser = true;
      virtualisation.emptyDiskImages = [
        {
          size = 1024;
          driveConfig.deviceExtraOpts = { inherit serial; };
        }
        {
          size = 1024;
          driveConfig.deviceExtraOpts.serial = "TESTBULK1";
        }
      ];
      # The test VM replaces every other fileSystems definition with its own.
      virtualisation.fileSystems =
        (module { inherit config lib pkgs; }).config.fileSystems
        // (second { inherit config lib pkgs; }).config.fileSystems;
      environment.systemPackages = [
        config.system.build.dataDiskFormat
        config.system.build.bulkDiskFormat
        pkgs.gptfdisk
      ];
    };
  testScript = ''
    dev = "/dev/disk/by-id/virtio-${serial}"
    fmt = "data-disk-format ERASE-${serial} < ${key}"

    machine.wait_for_unit("multi-user.target")
    machine.fail("mountpoint -q /data")
    machine.fail("su alice -c 'touch /data/x'")

    with subtest("refuses"):
        machine.succeed(f"sgdisk --new=1:0:0 {dev}", "udevadm settle", f"mkfs.ext4 -q {dev}-part1", "mkdir /old", f"mount {dev}-part1 /old", "touch /old/keep")
        assert "is mounted" in machine.fail(f"{fmt} 2>&1")
        # As a Nix build sandbox does: a private copy of the mount outlives umount.
        machine.succeed("systemd-run --unit=holder -p PrivateMounts=yes -p MountFlags=private sleep infinity", "sleep 1", "umount /old")
        assert "still uses it" in machine.fail(f"{fmt} 2>&1")
        machine.succeed("systemctl stop holder")
        assert "nothing done" in machine.fail("data-disk-format < ${key} 2>&1")
        assert "nothing done" in machine.fail("data-disk-format ERASE-OTHER < ${key} 2>&1")
        assert "too short" in machine.fail("echo short | data-disk-format ERASE-${serial} 2>&1")
        assert "run as root" in machine.fail("su alice -c '$(command -v data-disk-format) ERASE-${serial}' < ${key} 2>&1")
        machine.succeed(f"mount {dev}-part1 /old", "test -e /old/keep", "umount /old")

    with subtest("formats, and is there after a restart"):
        machine.succeed(fmt)
        for _ in range(5):
            assert "a data disk already" in machine.fail(f"{fmt} 2>&1")
        machine.succeed("bulk-disk-format ERASE-TESTBULK1 < ${key}")
        machine.shutdown()
        machine.wait_for_unit("multi-user.target")
        machine.wait_until_succeeds("mountpoint -q /data", timeout=60)
        assert "crypto_LUKS" in machine.succeed(f"lsblk -no FSTYPE {dev}")
        machine.succeed("su alice -c 'touch /data/games/x /data/models/x'")
        machine.fail("su alice -c 'touch /data/x'")
        machine.fail("su alice -c 'touch /data/vm/x'")
        assert "C" in machine.succeed("lsattr -d /data/vm").split()[0]
        machine.wait_until_succeeds("mountpoint -q /bulk", timeout=60)
        machine.succeed("su alice -c 'touch /bulk/archive/x'")
        for folder in [".cache/deep/go", ".cargo"]:
            machine.wait_until_succeeds(f"mountpoint -q /home/alice/{folder}", timeout=60)
            machine.succeed(f"su alice -c 'touch /home/alice/{folder}/x'")
        machine.succeed("test -e /data/cache/go/x", "su alice -c 'touch /home/alice/.cache/x /home/alice/.cache/deep/x'")
        machine.succeed("grep -rq TESTBULK1.*hdparm /etc/udev/rules.d")
        machine.succeed("findmnt -no OPTIONS /data | grep -q compress=zstd")
  '';
}
