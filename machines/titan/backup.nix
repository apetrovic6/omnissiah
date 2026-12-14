{ config, ... }:
let
  incus = "${config.virtualisation.incus.package}/bin/incus";
  staging = "/var/lib/incus-backup-staging";
in
{
  systemd.tmpfiles.rules = [ "d ${staging} 0700 root root -" ];

  # Host metadata only; never archive guest disks through the hypervisor.
  clan.core.state.incus-host = {
    folders = [ staging ];
    preBackupScript = ''
      set -euo pipefail
      umask 077
      install -d ${staging}/db ${staging}/certs
      rm -rf -- ${staging}/vms

      ${incus} admin sql local .dump > ${staging}/db/local.sql
      ${incus} admin sql global .dump > ${staging}/db/global.sql
      install -m 0600 -t ${staging}/certs /var/lib/incus/server.{crt,key}

      shopt -s nullglob
      for vm in /var/lib/incus/virtual-machines/*; do
        for f in qemu.nvram backup.yaml; do
          if [ -f "$vm/$f" ]; then
            # NVRAM may be a symlink to the actual EFI variables file.
            install -D -m 0600 "$vm/$f" "${staging}/vms/''${vm##*/}/$f"
          fi
        done
      done
    '';
  };
}
