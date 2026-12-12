# The NAS end of the backups (docs/manual.md "Backups", HOM-24): an append-only borg server
# in a container on the Synology (manjaca), and its nightly copy to Koofr. The NAS
# is not a clan machine, so this file only BUILDS what the user installs there:
#
#   nix build .#borg-nas-image              the container image (docker load tar):
#                                           borg (the clients' version), sshd, rclone
#   nix run .#borg-nas-authorized-keys      the container's authorized_keys, from the
#                                           clients' public `borgbackup` clan vars
#
# and, on the one machine named in `backup.koofrStatus.reader`
# (modules/cartographa/_chart.nix), the reader that turns the Koofr sync's status
# file into node_exporter metrics (flake.nixosModules.borg-nas-status, from the
# `base` service).
#
# Container layout (volumes; docs/manual.md "Backups" > "NAS setup"):
#   /backups          /volume1/borg/repos       one repository per client
#   /etc/borg-ssh     /volume1/borg/ssh         authorized_keys; ssh host key (made
#                                               on first start, kept across updates)
#   /config/rclone    /volume1/borg/rclone      rclone.conf (Koofr app password)
#   /status           <koofrStatus.share>/<subdir>  the sync's status .prom file
#   /var/log/borg-nas /volume1/borg/logs        one log per sync run, 30 days
#
# Koofr sync (`docker exec borg-nas koofr-sync`, DSM Task Scheduler, daily 06:00;
# ./_koofr-sync.nix): for each repository, `borg check --repository-only`, then
# `borg with-lock` holds its lock while rclone mirrors it to koofr:borg/<machine>,
# so no client writes mid-copy (clients wait up to 15 min,
# modules/rites/_borgbackup-client.nix). A repository that fails the check is not
# mirrored. Files rclone replaces or deletes on Koofr move to
# koofr:borg-old/<date>, purged 30 days after that date. The repositories are
# encrypted on the clients, so Koofr only ever holds ciphertext.
#
# Its result reaches the phone through the same path as everything else: it writes
# koofr_sync_* metrics to /status; the reader copies them into node_exporter every
# 10 minutes; vmalert's rules (failed, stale, missing, quota) go out through
# VMAlertmanager to ntfy (victoria-metrics/_custom-rules.nix `vm-backups`). A failed sync shows
# within the reader's interval, a sync that never runs as stale.
{ self, ... }:
let
  inherit (self.lib.backup) nas clients koofrStatus;
in
{
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      keys = import ./_borg-nas-keys.nix { inherit lib; };
      pubKeyPath = machine: self.lib.vars.machine machine "borgbackup" "borgbackup.ssh.pub";
      clientNames = lib.attrNames clients;
      generated = builtins.filter (m: builtins.pathExists (pubKeyPath m)) clientNames;
      missing = lib.subtractLists generated clientNames;
      # /bin/borg, not a store path: the file must keep working when the image is
      # rebuilt from a newer nixpkgs without regenerating it.
      authorizedKeys = pkgs.writeText "borg-nas-authorized_keys" (
        lib.concatMapStrings (
          machine:
          keys.line {
            borg = "/bin/borg";
            inherit (nas) base;
            inherit machine;
            publicKey = builtins.readFile (pubKeyPath machine);
          }
          + "\n"
        ) generated
      );

      # Synology's kernel has no seccomp filter support: the stock sshd's
      # pre-auth sandbox dies with `prctl(PR_SET_SECCOMP): Invalid argument` and
      # every connection closes before the banner. The sandbox is picked at build
      # time, and the rlimit one needs a select() Linux lacks, so build sshd without
      # it. Pre-auth stays privilege-separated: the unprivileged sshd user, chrooted
      # to /var/empty.
      openssh = pkgs.openssh.overrideAttrs (old: {
        configureFlags = (old.configureFlags or [ ]) ++ [ "--with-sandbox=no" ];
      });

      sshdConfig = pkgs.writeText "sshd_config" ''
        Port 22
        HostKey /run/borg-nas/ssh_host_ed25519_key
        AuthorizedKeysFile /run/borg-nas/authorized_keys
        AllowUsers ${nas.user}
        PermitRootLogin no
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        UsePAM no
        AllowTcpForwarding no
        AllowAgentForwarding no
        AllowStreamLocalForwarding no
        X11Forwarding no
        PermitTTY no
        PermitUserRC no
        PermitTunnel no
        PidFile /run/sshd.pid
        ClientAliveInterval 60
        LogLevel VERBOSE
        # Docker NATs every client to the bridge gateway, so sshd sees one source
        # address: a penalty for one would lock out all of them. Key-only auth
        # behind a forced command, LAN only.
        PerSourcePenalties no
      '';

      entrypoint = pkgs.writeShellApplication {
        name = "borg-nas-entrypoint";
        runtimeInputs = [
          pkgs.coreutils
          openssh
        ];
        text = ''
          umask 077
          if [ ! -s /etc/borg-ssh/authorized_keys ]; then
            echo "borg-nas: /etc/borg-ssh/authorized_keys is missing or empty (nix run .#borg-nas-authorized-keys)" >&2
            exit 1
          fi
          if [ ! -s /etc/borg-ssh/ssh_host_ed25519_key ]; then
            ssh-keygen -q -t ed25519 -N "" -C borg-nas -f /etc/borg-ssh/ssh_host_ed25519_key
            echo "borg-nas: new host key; pin it in modules/cartographa/_chart.nix backup.nas.hostKey:" >&2
            cat /etc/borg-ssh/ssh_host_ed25519_key.pub >&2
          fi
          # Copies with ownership and modes sshd's StrictModes accepts, whatever DSM
          # did to the volume. A changed authorized_keys needs a container restart.
          install -d -m 0755 /run/borg-nas /run/sshd
          install -m 0600 -o root -g root /etc/borg-ssh/ssh_host_ed25519_key /run/borg-nas/ssh_host_ed25519_key
          install -m 0644 -o root -g root /etc/borg-ssh/authorized_keys /run/borg-nas/authorized_keys
          install -d -m 0700 -o ${nas.user} -g ${nas.user} /home/${nas.user}
          chown ${nas.user}:${nas.user} ${nas.base}
          chmod 0700 ${nas.base}
          # 0755: a DSM-made folder can be mode 000 plus an ACL, and the reader
          # (backup.koofrStatus.reader) must be able to read /status over NFS.
          for dir in /status /var/log/borg-nas; do
            if [ -d "$dir" ]; then
              chown ${nas.user}:${nas.user} "$dir"
              chmod 0755 "$dir"
            fi
          done
          # sshd re-executes itself, so it refuses a relative argv[0].
          exec ${openssh}/bin/sshd -D -e -f ${sshdConfig}
        '';
      };

      koofrSync = import ./_koofr-sync.nix {
        inherit pkgs nas koofrStatus;
      };

      etc = pkgs.runCommand "borg-nas-etc" { } ''
        mkdir -p $out/etc
        cat > $out/etc/passwd <<EOF
        root:x:0:0:root:/root:/bin/bash
        sshd:x:74:74:sshd privilege separation:/var/empty:/bin/false
        ${nas.user}:*:1000:1000:borg:/home/${nas.user}:/bin/bash
        EOF
        cat > $out/etc/group <<EOF
        root:x:0:
        sshd:x:74:
        ${nas.user}:x:1000:
        EOF
        cat > $out/etc/nsswitch.conf <<EOF
        passwd: files
        group: files
        hosts: files dns
        EOF
      '';
    in
    {
      packages.borg-nas-image = pkgs.dockerTools.buildLayeredImage {
        name = "borg-nas";
        tag = "latest";
        contents = with pkgs; [
          bashInteractive
          borgbackup
          cacert
          coreutils
          entrypoint
          etc
          koofrSync
          openssh
          rclone
        ];
        extraCommands = ''
          mkdir -p tmp var/empty run home ${lib.removePrefix "/" nas.base} status config/rclone var/log/borg-nas etc/borg-ssh
          chmod 1777 tmp
        '';
        config = {
          Entrypoint = [ "/bin/borg-nas-entrypoint" ];
          ExposedPorts."22/tcp" = { };
          Env = [
            "PATH=/bin"
            "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
            "TZ=UTC"
          ];
        };
      };

      packages.borg-nas-authorized-keys = pkgs.writeShellApplication {
        name = "borg-nas-authorized-keys";
        text = ''
          ${lib.optionalString (missing != [ ]) ''
            echo "borg-nas-authorized-keys: no borgbackup key yet for: ${lib.concatStringsSep " " missing} (clan vars generate <machine>); left out" >&2
          ''}
          cat ${authorizedKeys}
        '';
      };
    };

  flake.nixosModules.borg-nas-status =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      src = "${koofrStatus.mountPoint}/${koofrStatus.subdir}/${koofrStatus.file}";
      textfileDir = config.services.imperium.nodeExporter.textfileDirectory;
    in
    lib.mkIf (config.networking.hostName == koofrStatus.reader) {
      assertions = [
        {
          assertion = config.fileSystems ? ${koofrStatus.mountPoint};
          message = "${koofrStatus.reader} reads the Koofr sync status from ${koofrStatus.mountPoint}, which it does not mount (backup.koofrStatus in modules/cartographa/_chart.nix).";
        }
        {
          assertion = config.services.imperium.nodeExporter.enable;
          message = "${koofrStatus.reader} reports the Koofr sync through node_exporter, which is off.";
        }
      ];

      # Copies the NAS container's status file into the textfile directory, keeping
      # only koofr_sync_* lines (it comes from outside the flake). The source is on
      # NFS: a hung read would stall a scrape, a timed-out copy only this unit. If
      # the file can't be read (before the first sync, NAS down) the old copy stays
      # and the unit still succeeds: KoofrSyncStale/KoofrSyncMissing cover that,
      # and a failed unit would page a second time through the failed-unit alert.
      systemd.services.koofr-sync-status = {
        description = "Copy the Koofr sync status from the NAS into node_exporter";
        path = with pkgs; [
          coreutils
          gnugrep
        ];
        serviceConfig.Type = "oneshot";
        script = ''
          raw=$(timeout -k 5 30 cat -- ${src}) || {
            echo "cannot read ${src}; keeping the previous copy" >&2
            exit 0
          }
          filtered=$(printf '%s\n' "$raw" | grep -E '^(# (HELP|TYPE) koofr_sync_[a-z_]+ .*|koofr_sync_[a-z_]+ [-+0-9.eE]+)$' || true)
          if [ -z "$filtered" ]; then
            echo "no koofr_sync_ metrics in ${src}; keeping the previous copy" >&2
            exit 0
          fi
          printf '%s\n' "$filtered" > ${textfileDir}/koofr-sync.prom.tmp
          mv ${textfileDir}/koofr-sync.prom.tmp ${textfileDir}/koofr-sync.prom
        '';
      };
      systemd.timers.koofr-sync-status = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*:0/10";
          RandomizedDelaySec = "1m";
        };
      };
    };
}
