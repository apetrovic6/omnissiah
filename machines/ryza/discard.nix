# Discards from ryza's btrfs, paced so they don't stall mars's etcd (HOM-50).
#
# ryza's disk is a thin volume in pve2's `storage` pool, next to mars's. The
# btrfs mounts with `discard=async` (the kernel default on a non-rotational
# disk), which by default sends 64 MiB discards back to back with no byte
# limit. Freeing a finished slot's images (multi-GB overlay, var and
# swapfile) became discard bursts of 110 MB/s and 1.5 GB/s on 2026-11-29, the
# only two windows where mars's WAL fsync p99 hit 32 ms. QEMU's disk throttle
# (manufactorum.nix) does not cover discards, so they are paced here.
#
# fs/btrfs/discard.c (v6.18): each async run discards one free-space entry,
# cut to max_discard_size. The next run waits the larger of
# prev_bytes / kbps_limit (not clamped) and 1000 / iops_limit ms. So which
# limit binds depends on the entry size. Above kbps_limit / iops_limit
# (20 MiB/s / 100 = about 200 KiB) the byte limit binds: 16 MiB pieces go
# out about 1.25 per second, 20 MiB/s in total. Below it, the op limit binds
# and throughput is 100 x the entry size. Fragmented frees of compressed CoW
# images can be small, which is why iops_limit is 100 and not lower.
#
# Why 20 MiB/s: in the idle period on 2026-11-29 ryza's discards peaked
# around 30 MB/s, and mars stayed at <=8 ms; the CI windows at 16 ms peaked
# at 14 MB/s or less, and the 32 ms ones had 110 MB/s and 1.5 GB/s.
#
# If the backlog keeps growing across jobs, the docs/manual.md runbook ("Disk limits
# on pve2") decides which limit to raise: look at discardable_bytes /
# discardable_extents first. If mars still spikes on discards, lower
# kbps_limit to 10240.
#
# The tmpfiles rules run at boot after local-fs.target and again on every
# switch, so a deploy applies them live. The glob only matches mounted
# filesystems: /sys/fs/btrfs/features has no discard/.
{
  systemd.tmpfiles.rules = [
    "w /sys/fs/btrfs/*/discard/kbps_limit - - - - 20480"
    "w /sys/fs/btrfs/*/discard/max_discard_size - - - - 16777216"
    "w /sys/fs/btrfs/*/discard/iops_limit - - - - 100"
  ];

  # fstrim stays on. On mount, btrfs treats all loaded free space as already
  # trimmed under discard=async (btrfs_add_new_free_space ->
  # btrfs_add_free_space_async_trimmed, v6.18), and unmount cancels the
  # queued work: a backlog still queued at a reboot is lost until that space
  # is reused and freed again, and until then only fstrim returns it to the
  # thin pool. FITRIM bypasses kbps_limit (it
  # trimmed 172 GiB in 2 s on 2026-11-23), so it runs at a fixed quiet hour:
  # no random delay, and no catch-up at boot, which could land mid-CI after a
  # deploy reboot. Clear of nix.optimise (03:45) and the Machines workflow
  # (04:00 UTC); stygies trims at 01:30.
  services.fstrim.interval = "Sun 03:30";
  systemd.timers.fstrim.timerConfig = {
    Persistent = false;
    RandomizedDelaySec = 0;
    AccuracySec = "1min";
  };
}
