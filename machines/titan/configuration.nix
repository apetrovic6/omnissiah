{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  inherit (import ../../modules/cartographa/_cartographa.nix)
    hosts
    lan
    noosphere
    pendingCutover
    titanUI
    ;
  pending = builtins.elem "titan" pendingCutover;
  scrapeIps = lib.concatStringsSep ", " (
    builtins.attrValues config.services.imperium.nodeExporter.scrapeSources
  );
  incus = "${config.virtualisation.incus.package}/bin/incus";
  incusUI = "https://${self.lib.hosts.titan.ip}:${toString titanUI.port}";
  clientCert = self.lib.vars.machine "titan" "incus-ui-client" "client.crt";
in
{
  imports = [
    self.nixosModules.incus-hypervisor
    ./disko.nix
    ./network.nix
    ./instances.nix
    ./backup.nix
  ];

  # CI can evaluate and build without the installer's facter.json.
  nixpkgs.hostPlatform = "x86_64-linux";
  system.stateVersion = "27.05";

  # Rebooting the hypervisor affects all four guests; update it explicitly.
  clan.core.deployment.requireExplicitUpdate = true;
  # Do not fall back to Clan's DNS-derived target while an address is reserved.
  clan.core.networking.targetHost = lib.mkIf pending (lib.mkForce null);

  networking.hostId = "74697461"; # "tita" in hex

  # HOM-209 Phase 5 imports the staged qcow2 images from the NAS over NFSv3
  # (read-only, nolock; nfs in supportedFilesystems below) and converts them
  # with qemu-img; keep both for restores and later imports.
  environment.systemPackages = [ pkgs.qemu-utils ];
  boot = {
    supportedFilesystems = [
      "zfs"
      "nfs"
    ];
    zfs = {
      extraPools = [ "tank" ];
      forceImportRoot = false;
      forceImportAll = false;
    };
    initrd.availableKernelModules = [ "nvme" ];
    kernelModules = [ "kvm-intel" ];
    extraModprobeConfig = "options kvm_intel nested=1";
    kernelParams = [
      "zfs.zfs_arc_max=2147483648"
      "zfs.zfs_arc_min=536870912"
    ];
  };

  services = {
    imperium.logShipping.enable = lib.mkIf pending (lib.mkForce false);
    openssh.enable = true;
    zfs = {
      autoScrub = {
        enable = true;
        interval = "monthly";
        pools = [ "tank" ];
      };
      trim.enable = true;
    };
    prometheus.exporters.node.enabledCollectors = [ "zfs" ];
  };

  # Incus reports usage of tank/incus, not the physical pool. Read tank
  # directly for the 20% free floor, including allocations outside Incus.
  systemd.services.zpool-capacity = {
    description = "Publish tank capacity to node_exporter";
    after = [ "zfs-import-tank.service" ];
    startAt = "*-*-* *:*:00";
    path = [ config.boot.zfs.package ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -eu
      metrics=${config.services.imperium.nodeExporter.textfileDirectory}/zpool-tank.prom
      trap 'rm -f "$metrics" "$metrics.tmp"' EXIT
      stats=$(zpool list -Hp -o allocated,size tank)
      read -r allocated size <<< "$stats"
      printf 'titan_zpool_allocated_bytes{zpool="tank"} %s\ntitan_zpool_size_bytes{zpool="tank"} %s\n' \
        "$allocated" "$size" > "$metrics.tmp"
      mv "$metrics.tmp" "$metrics"
      trap - EXIT
    '';
  };

  imperium.dashboard.incus = lib.mkIf (!pending) {
    title = "Incus (titan)";
    description = "Hypervisor: mars, ryza, stygies, lucius";
    category = "infra";
    url = incusUI;
    # The server-info endpoint answers JSON without logging in to Incus.
    checkUrl = "${incusUI}/1.0";
    icon = "di:incus";
    allowInsecure = true; # Self-signed certificate on a raw LAN IP.
  };

  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 25;
  };

  virtualisation.incus = {
    enable = true;
    package = pkgs.incus-lts;
    ui.enable = true;
    softDaemonRestart = true;
    socketActivation = false;
    preseed = {
      config = {
        "core.https_address" = "${hosts.titan.ip}:${toString titanUI.port}";
        "core.metrics_address" = "${hosts.titan.ip}:8444";
        "core.metrics_authentication" = "false";
        "oidc.issuer" = "https://${noosphere.sso.provider}.${noosphere.domain}";
        "oidc.client.id" = titanUI.clientId;
        "oidc.scopes" = "openid,email,profile";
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
            };
          };
        }
      ];
    };
  };

  systemd.services.incus = {
    after = [ "zfs-import-tank.service" ];
    requires = [ "zfs-import-tank.service" ];
  };

  # Pocket ID might be down while guests are down. Keep a separate client
  # certificate whose private material stays encrypted in Clan, off the host.
  clan.core.vars.generators.incus-ui-client = {
    files = {
      "client.crt".secret = false;
      "client.key".deploy = false;
      "p12-password".deploy = false;
      "client.p12".deploy = false;
    };
    runtimeInputs = [ pkgs.openssl ];
    script = ''
      umask 077
      openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -noenc -config /dev/null -days 3650 -subj '/CN=titan-incus-break-glass' \
        -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'keyUsage=critical,digitalSignature' \
        -addext 'extendedKeyUsage=clientAuth' \
        -keyout "$out/client.key" -out "$out/client.crt"
      openssl rand -hex 24 > "$out/p12-password"
      openssl pkcs12 -export -inkey "$out/client.key" -in "$out/client.crt" \
        -name 'titan Incus break-glass' -passout "file:$out/p12-password" -out "$out/client.p12"
    '';
  };

  # Preseed POSTs certificates again on every daemon start, and Incus returns
  # 409 for a duplicate fingerprint. Enroll separately, by fingerprint.
  systemd.services.incus-ui-client = {
    description = "Enroll the Incus break-glass client certificate";
    wantedBy = [ "incus.service" ];
    requires = [ "incus.service" ];
    after = [ "incus.service" ];
    partOf = [ "incus.service" ];
    path = [
      pkgs.openssl
      pkgs.jq
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      hash=$(openssl x509 -in ${clientCert} -outform DER | sha256sum)
      fingerprint=''${hash%% *}
      enrolled=$(${incus} query /1.0/certificates | jq --arg url "/1.0/certificates/$fingerprint" 'index($url)')
      if [ "$enrolled" = null ]; then
        ${incus} config trust add-certificate ${clientCert} --name titan-break-glass
      fi
    '';
  };

  networking.firewall.extraInputRules = ''
    ip saddr ${lan.cidr} tcp dport ${toString titanUI.port} accept comment "incus-ui-lan"
    ip saddr { ${scrapeIps} } tcp dport 8444 accept comment "incus-metrics-cluster"
  '';
}
