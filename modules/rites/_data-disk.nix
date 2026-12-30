# A workstation's extra drive as /<name> (HOM-210): LUKS, unlocked by a key from
# the (encrypted) root disk, then btrfs. For things that can be downloaded again.
#
# `nofail` everywhere: the workstation boots without the drive. The mountpoint is
# 0555 then, so programs get an error instead of filling the root disk.
#
# `system.build.<name>DiskFormat` erases the drive, by hand and once: docs/manual.md
# "Workstation data disks (HOM-210)". Tested by ./_data-disk-test.nix.
{
  name ? "data", # also the mapper, the key's var and the partition label
  device, # /dev/disk/by-id/..., the whole drive
  serial,
  user,
  folders ? [ ], # subvolumes the user owns
  rootFolders ? [ ], # subvolumes for disk images: root's, no copy-on-write
  homeFolders ? { }, # path in the user's home = path on the drive, mounted there
  parkHeads ? true, # false: a hard drive that parks its heads every few seconds
  keyFile ? null, # only the test sets it
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  partLabel = "workstation-${name}";
  mapper = "${name}-format";
  home = "/home/${user}";
  # Every directory between the home and the mountpoint.
  parents = lib.unique (
    lib.concatMap (
      path:
      let
        parts = lib.init (lib.splitString "/" path);
      in
      lib.genList (n: "${home}/${lib.concatStringsSep "/" (lib.take (n + 1) parts)}") (lib.length parts)
    ) (lib.attrNames homeFolders)
  );
  key =
    if keyFile != null then
      keyFile
    else
      config.clan.core.vars.generators."${name}-disk-key".files.key.path;
in
{
  config = {
    environment.etc.crypttab.text = ''
      ${name} /dev/disk/by-partlabel/${partLabel} ${key} luks,discard,nofail,x-systemd.device-timeout=30s
    '';

    fileSystems = {
      "/${name}" = {
        device = "/dev/mapper/${name}";
        fsType = "btrfs";
        options = [
          "compress=zstd"
          "noatime"
          "nofail"
          "x-systemd.device-timeout=30s"
        ];
      };
    }
    // lib.mapAttrs' (
      path: folder:
      lib.nameValuePair "${home}/${path}" {
        device = "/${name}/${folder}";
        fsType = "none";
        options = [
          "bind"
          "nofail"
          "x-systemd.requires=${name}-home-folders.service"
        ];
      }
    ) homeFolders;

    # systemd would create both ends of these mounts as root.
    systemd.services."${name}-home-folders" = lib.mkIf (homeFolders != { }) {
      description = "Create the folders /${name} provides in ${home}";
      unitConfig.RequiresMountsFor = [ "/${name}" ] ++ parents;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        install -d -o ${user} -g ${toString config.users.users.${user}.group} ${
          lib.escapeShellArgs (parents ++ map (f: "/${name}/${f}") (lib.attrValues homeFolders))
        }
      '';
    };

    services.btrfs.autoScrub.fileSystems = [ "/${name}" ];

    systemd.tmpfiles.rules = [ "d /${name} 0555 root root -" ];

    system.build."${name}DiskFormat" = pkgs.writeShellApplication {
      name = "${name}-disk-format";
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
        die() { echo "${name}-disk-format: $*" >&2; exit 1; }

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
        printf %s "$key" | cryptsetup open --key-file - "$part" ${mapper}
        mnt=$(mktemp -d)
        trap 'umount "$mnt" 2>/dev/null || true; cryptsetup close ${mapper} || true; rmdir "$mnt"' EXIT
        mkfs.btrfs --quiet --label ${name} /dev/mapper/${mapper}
        mount /dev/mapper/${mapper} "$mnt"
        ${lib.concatMapStringsSep "\n" (f: ''btrfs subvolume create "$mnt/${f}"'') (folders ++ rootFolders)}
        ${lib.concatMapStringsSep "\n" (f: ''chown ${lib.escapeShellArg user}: "$mnt/${f}"'') folders}
        # Images fragment badly with copy-on-write.
        ${lib.concatMapStringsSep "\n" (f: ''chattr +C "$mnt/${f}"'') rootFolders}
        echo "${name}-disk-format: done"
      '';
    };
  }
  // lib.optionalAttrs (!parkHeads) {
    # 254: the most active setting that still lets the drive manage itself. It
    # forgets this when it loses power, so also after a suspend.
    services.udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", ENV{ID_SERIAL_SHORT}=="${serial}", RUN+="${lib.getExe pkgs.hdparm} -B 254 $devnode"
    '';
    powerManagement.resumeCommands = ''
      ${lib.getExe pkgs.hdparm} -B 254 ${device} || true
    '';
  }
  // lib.optionalAttrs (keyFile == null) {
    clan.core.vars.generators."${name}-disk-key" = {
      files.key = { };
      runtimeInputs = [ pkgs.openssl ];
      script = ''
        openssl rand -hex 32 | tr -d '\n' > "$out"/key
      '';
    };
  };
}
