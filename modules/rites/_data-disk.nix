# A workstation's second drive as /data (HOM-210): LUKS, unlocked by a key from
# the (encrypted) root disk, then btrfs. For things that can be downloaded again.
#
# `nofail` everywhere: the workstation boots without the drive. The mountpoint is
# 0555 then, so programs get an error instead of filling the root disk.
#
# `system.build.dataDiskFormat` erases the drive, by hand and once: docs/manual.md
# "Workstation /data disk (HOM-210)". Tested by ./_data-disk-test.nix.
{
  device, # /dev/disk/by-id/..., the whole drive
  serial,
  user,
  keyFile ? null, # only the test sets it
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  partLabel = "workstation-data";
  key =
    if keyFile != null then keyFile else config.clan.core.vars.generators.data-disk-key.files.key.path;
in
{
  config = {
    environment.etc.crypttab.text = ''
      data /dev/disk/by-partlabel/${partLabel} ${key} luks,discard,nofail,x-systemd.device-timeout=30s
    '';

    fileSystems."/data" = {
      device = "/dev/mapper/data";
      fsType = "btrfs";
      options = [
        "compress=zstd"
        "noatime"
        "nofail"
        "x-systemd.device-timeout=30s"
      ];
    };

    services.btrfs.autoScrub.fileSystems = [ "/data" ];

    systemd.tmpfiles.rules = [ "d /data 0555 root root -" ];

    system.build.dataDiskFormat = pkgs.writeShellApplication {
      name = "data-disk-format";
      runtimeInputs = [
        pkgs.btrfs-progs
        pkgs.coreutils
        pkgs.cryptsetup
        pkgs.e2fsprogs
        pkgs.gawk
        pkgs.gnugrep
        pkgs.gptfdisk
        pkgs.systemd
        pkgs.util-linux
      ];
      text = ''
        dev=${lib.escapeShellArg device}
        serial=${lib.escapeShellArg serial}
        die() { echo "data-disk-format: $*" >&2; exit 1; }

        [ "$(id -u)" = 0 ] || die "run as root"
        [ -b "$dev" ] || die "$dev is not there"
        disk=$(realpath "$dev")
        [ "$(lsblk -dno TYPE "$disk")" = disk ] || die "$disk is not a whole drive"
        [ "$(lsblk -dno SERIAL "$disk" | tr -d ' ')" = "$serial" ] || die "$disk has another serial number"
        lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTLABEL,MOUNTPOINTS,MODEL,SERIAL "$disk"
        [ -z "$(lsblk -no MOUNTPOINTS "$disk" | tr -d '[:space:]')" ] || die "something on it is mounted"
        [ "$(lsblk -no TYPE "$disk" | grep -cvE '^(disk|part)$')" = 0 ] || die "something on it is open"
        # From the drive itself: udev's copy is briefly empty after a re-read.
        table=$(sgdisk --print "$disk" 2>&1 || true)
        [[ "$table" != *${partLabel}* ]] || die "it is a data disk already"
        # A Nix build sandbox can keep an unmounted filesystem mounted, out of sight.
        udevadm settle
        blockdev --rereadpt "$disk" || die "a program still uses it (a running Nix build?)"
        udevadm settle
        [ "''${1:-}" = "ERASE-$serial" ] || die "nothing done. To erase everything above, pass ERASE-$serial"

        [ ! -t 0 ] || die "pipe the key in"
        key=$(cat)
        [ "''${#key}" -ge 32 ] || die "the key on stdin is too short"

        wipefs --all --force "$disk"
        sgdisk --zap-all "$disk"
        sgdisk --new=1:0:0 --typecode=1:8309 --change-name=1:${partLabel} "$disk"
        udevadm settle
        part=$(lsblk -lnpo NAME,TYPE "$disk" | awk '$2 == "part" { print $1 }')
        [ -b "$part" ] || die "no partition after partitioning"

        printf %s "$key" | cryptsetup luksFormat --batch-mode --type luks2 --key-file - "$part"
        printf %s "$key" | cryptsetup open --key-file - "$part" data-format
        mnt=$(mktemp -d)
        trap 'umount "$mnt" 2>/dev/null || true; cryptsetup close data-format || true; rmdir "$mnt"' EXIT
        mkfs.btrfs --quiet --label data /dev/mapper/data-format
        mount /dev/mapper/data-format "$mnt"
        for s in games models vm ci; do btrfs subvolume create "$mnt/$s"; done
        chown ${lib.escapeShellArg user}: "$mnt/games" "$mnt/models"
        # Images fragment badly with copy-on-write.
        chattr +C "$mnt/vm" "$mnt/ci"
        echo "data-disk-format: done"
      '';
    };
  }
  // lib.optionalAttrs (keyFile == null) {
    clan.core.vars.generators.data-disk-key = {
      files.key = { };
      runtimeInputs = [ pkgs.openssl ];
      script = ''
        openssl rand -hex 32 | tr -d '\n' > "$out"/key
      '';
    };
  };
}
