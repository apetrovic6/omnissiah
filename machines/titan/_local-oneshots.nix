{
  lib,
  pkgs,
  zfsPackage,
  textfileDirectory,
  incusPackage,
  clientCert,
}:
let
  hardening = import ../../modules/rites/_systemd-hardening.nix;
  incus = lib.getExe' incusPackage "incus";
in
{
  # Incus reports usage of tank/incus, not the physical pool.
  zpool-capacity = {
    description = "Publish tank capacity to node_exporter";
    wants = [ "systemd-tmpfiles-setup.service" ];
    after = [
      "zfs-import-tank.service"
      "systemd-tmpfiles-setup.service"
    ];
    unitConfig.RequiresMountsFor = [ textfileDirectory ];
    startAt = "*-*-* *:*:00";
    path = [ zfsPackage ];
    serviceConfig = hardening.default // {
      Type = "oneshot";
      ReadWritePaths = [ textfileDirectory ];
      # libzfs opens the real control device O_RDWR even for this read-only query.
      PrivateDevices = false;
      DevicePolicy = "closed";
      DeviceAllow = [ "/dev/zfs rw" ];
      RestrictAddressFamilies = [ "AF_UNIX" ];
      SystemCallFilter = [ "@system-service" ];
      MemoryDenyWriteExecute = true;
    };
    script = ''
      set -eu
      metrics=${lib.escapeShellArg textfileDirectory}/zpool-tank.prom
      stats=$(zpool list -Hp -o allocated,size tank)
      read -r allocated size <<< "$stats"
      trap 'rm -f -- "$metrics.tmp"' EXIT
      printf 'titan_zpool_allocated_bytes{zpool="tank"} %s\ntitan_zpool_size_bytes{zpool="tank"} %s\n' \
        "$allocated" "$size" > "$metrics.tmp"
      mv -fT -- "$metrics.tmp" "$metrics"
      trap - EXIT
    '';
  };

  # Incus returns 409 on duplicate enrollment; probe the fingerprint first.
  incus-ui-client = {
    description = "Enroll the Incus break-glass client certificate";
    wantedBy = [ "incus.service" ];
    requires = [ "incus.service" ];
    after = [ "incus.service" ];
    partOf = [ "incus.service" ];
    path = [
      pkgs.openssl
      pkgs.jq
    ];
    environment = {
      INCUS_CONF = "/run/incus-ui-client";
      INCUS_REMOTE = "local";
    };
    serviceConfig = hardening.default // {
      Type = "oneshot";
      RemainAfterExit = true;
      RuntimeDirectory = "incus-ui-client";
      RuntimeDirectoryMode = "0700";
      PrivateDevices = true;
      RestrictAddressFamilies = [ "AF_UNIX" ];
      SystemCallFilter = [ "@system-service" ];
      MemoryDenyWriteExecute = true;
    };
    script = ''
      set -euo pipefail
      cert=${lib.escapeShellArg clientCert}
      hash=$(openssl x509 -in "$cert" -outform DER | sha256sum)
      fingerprint=''${hash%% *}
      enrolled=$(${incus} query local:/1.0/certificates | jq --arg url "/1.0/certificates/$fingerprint" 'index($url)')
      if [ "$enrolled" = null ]; then
        ${incus} config trust add-certificate local: "$cert" --name titan-break-glass
      fi
    '';
  };
}
