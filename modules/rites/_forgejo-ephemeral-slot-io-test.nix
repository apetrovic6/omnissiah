# The node slot write limit (io.max via IOWriteBandwidthMax on the slot slice)
# on a node's storage shape: an ext4 partition at /mnt/storage, images opened
# O_DIRECT. Uses the generated slice settings and preflights of luna-eph-1
# and terra-eph-1, and Luna's forgejo.slice unit. Ryza's slots have no write
# limit (buffered btrfs); asserted at eval here and in the node-firewall check.
#
# The node starts like a live host before the deploy: its slot slice already
# running without the write limit and forgejo.slice only implicit (weight 100).
# The test then adds what the switch adds (the forgejo.slice unit, the slice's
# IOWriteBandwidthMax) and daemon-reloads, as switch-to-configuration does
# (it never restarts slices), and checks both apply to the running slice.
{
  self,
  pkgs,
  lib,
}:
let
  cfg = self.nixosConfigurations.luna.config;
  data = cfg.services.imperium.forgejoEphemeral.internal.slots.luna-eph-1;
  sliceConfig = cfg.systemd.slices.forgejo-ephemeral.sliceConfig;
  terra = self.nixosConfigurations.terra.config;
  terraData = terra.services.imperium.forgejoEphemeral.internal.slots.terra-eph-1;
  ryza = self.nixosConfigurations.ryza.config;
  ryzaSlots = ryza.services.imperium.forgejoEphemeral.internal.slots;
  rate = data.writeMBps;
  stateDir = cfg.microvm.stateDir;
  forgejoSlice = "${cfg.systemd.units."forgejo.slice".unit}/forgejo.slice";
  ioDropIn =
    host: limit:
    pkgs.writeText "${host}-io.conf" ''
      [Slice]
      IOWriteBandwidthMax=${limit}
    '';
  lunaIoDropIn = ioDropIn "luna" sliceConfig.IOWriteBandwidthMax;
  terraIoDropIn = ioDropIn "terra" terra.systemd.slices.forgejo-ephemeral.sliceConfig.IOWriteBandwidthMax;
in
assert lib.assertMsg (rate == 40) "slot-io: expected the 40 MB/s node write limit";
assert lib.assertMsg (
  stateDir == "/mnt/storage/microvms"
) "slot-io: the node slot images moved; update the fixture's mount";
assert lib.assertMsg (
  lib.all (data: data.writeMBps == null) (builtins.attrValues ryzaSlots)
  && lib.all (slice: !(ryza.systemd.slices.${slice}.sliceConfig ? IOWriteBandwidthMax)) [
    "forgejo-ephemeral"
    "forgejo-ephemeral2"
  ]
) "slot-io: Ryza's slots must have no write limit";
pkgs.testers.runNixOSTest {
  name = "forgejo-ephemeral-slot-io";
  nodes.luna = {
    virtualisation.emptyDiskImages = [ 2048 ];
    virtualisation.memorySize = 1536;
    # The slot slice as it runs today, before the deploy: no write limit.
    systemd.slices.forgejo-ephemeral.sliceConfig = builtins.removeAttrs sliceConfig [
      "IOWriteBandwidthMax"
      "MemoryHigh"
      "MemoryMax"
    ];
    environment.systemPackages = [
      pkgs.e2fsprogs
      pkgs.util-linux
      (pkgs.writeShellScriptBin "slot-io-preflight" "exec ${data.ioPreflight}")
      (pkgs.writeShellScriptBin "terra-io-preflight" "exec ${terraData.ioPreflight}")
    ];
  };
  testScript = ''
    import time

    rate = ${toString rate}
    sdir = "${stateDir}"
    slice = "forgejo-ephemeral.slice"
    start_all()

    def io_max():
        cgroup = luna.succeed(f"systemctl show -P ControlGroup {slice}").strip()
        return luna.succeed(f"cat /sys/fs/cgroup{cgroup}/io.max").strip()

    def write_rate(path, mib, flags, in_slice=True):
        unit = f"systemd-run --wait --quiet --pipe --slice={slice} " if in_slice else ""
        luna.succeed(f"rm -f {path}")
        begin = time.monotonic()
        luna.succeed(f"{unit}dd if=/dev/zero of={path} bs=1M count={mib} {flags} status=none")
        return mib * 1048576 / (time.monotonic() - begin) / 1e6

    def apply_io_drop_in(path):
        luna.succeed(f"install -Dm0644 {path} /run/systemd/system/{slice}.d/io.conf",
                     "systemctl daemon-reload")

    luna.wait_for_unit("multi-user.target")
    # A node: ext4 on the second disk's partition at /mnt/storage.
    luna.succeed("echo ',,L' | sfdisk -q /dev/vdb", "udevadm settle",
                 "mkfs.ext4 -q /dev/vdb1", "mkdir -p /mnt/storage",
                 "mount /dev/vdb1 /mnt/storage", "mkdir -p /mnt/storage/microvms")
    disk = luna.succeed("cat /sys/class/block/vdb/dev").strip()
    root = luna.succeed("cat /sys/class/block/vda/dev").strip()
    # The slot slice is running, as on a live host before the deploy.
    luna.succeed(f"systemd-run --unit=holder --slice={slice} sleep infinity")

    with subtest("a switch applies forgejo.slice's weight and the write limit to the running slices"):
        assert luna.succeed("cat /sys/fs/cgroup/forgejo.slice/cpu.weight").strip() == "100"
        assert io_max() == "", io_max()
        status, output = luna.execute("slot-io-preflight 2>&1")
        assert status != 0 and f"refusing to boot without the {rate} MB/s write limit" in output, output
        luna.succeed("install -m 0644 ${forgejoSlice} /run/systemd/system/forgejo.slice")
        apply_io_drop_in("${lunaIoDropIn}")
        weight = luna.succeed("cat /sys/fs/cgroup/forgejo.slice/cpu.weight").strip()
        limits = io_max()
        print(f"after daemon-reload forgejo.slice cpu.weight={weight}, io.max={limits!r}")
        assert weight == "20", weight
        assert limits.startswith(f"{disk} ") and f" wbps={rate * 1000000} " in limits + " ", (disk, limits)
        luna.succeed("slot-io-preflight")

    with subtest(f"writes in the slice are capped at {rate} MB/s; outside they are not"):
        path = f"{sdir}/probe.img"
        mib = rate * 4
        free = write_rate(path, mib, "oflag=direct", in_slice=False)
        print(f"unthrottled O_DIRECT {free:.0f} MB/s")
        assert free > 2 * rate, free
        for flags in ("oflag=direct", "conv=fsync"):
            got = write_rate(path, mib, flags)
            print(f"in {slice}, {flags}: {got:.1f} MB/s (limit {rate})")
            assert 0.5 * rate <= got <= 1.15 * rate, (flags, got)
        luna.succeed(f"rm -f {path}")

    with subtest("Terra's 120 MB/s override applies to the image disk and the boot preflight"):
        status, output = luna.execute("terra-io-preflight 2>&1")
        assert status != 0 and "refusing to boot without the 120 MB/s write limit" in output, output
        apply_io_drop_in("${terraIoDropIn}")
        limits = io_max()
        assert limits.startswith(f"{disk} ") and " wbps=120000000 " in limits + " ", (disk, limits)
        luna.succeed("terra-io-preflight")
        apply_io_drop_in("${lunaIoDropIn}")
        luna.succeed("slot-io-preflight")

    with subtest("the io preflight refuses a missing or misplaced limit"):
        cgroup = luna.succeed(f"systemctl show -P ControlGroup {slice}").strip()
        for broken in (f"{disk} wbps=max", f"{disk} wbps={rate * 2000000}"):
            luna.succeed(f"echo '{broken}' > /sys/fs/cgroup{cgroup}/io.max")
            status, output = luna.execute("slot-io-preflight 2>&1")
            assert status != 0 and f"no wbps for vdb ({disk})" in output, (broken, output)
        # The limit on the wrong disk only (a path resolved while
        # /mnt/storage was not mounted would land on the root disk).
        luna.succeed(f"echo '{disk} wbps=max' > /sys/fs/cgroup{cgroup}/io.max",
                     f"echo '{root} wbps={rate * 1000000}' > /sys/fs/cgroup{cgroup}/io.max")
        status, output = luna.execute("slot-io-preflight 2>&1")
        assert status != 0 and f"no wbps for vdb ({disk})" in output, output
        # docs/manual.md's runtime fallback puts the configured limit back.
        luna.succeed(f"echo '{root} wbps=max' > /sys/fs/cgroup{cgroup}/io.max",
                     f"systemctl set-property --runtime {slice} 'IOWriteBandwidthMax={sdir} {rate * 1000000}'")
        luna.succeed("slot-io-preflight")
  '';
}
