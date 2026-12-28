{ self, pkgs }:
let
  configDir = "/var/lib/hass";
  passwordFile = "/run/hass-test-password";
  cert = "/run/incus-test.crt";
  password = "fixture-password";
  incusPackage = pkgs.incus-lts;
in
pkgs.testers.runNixOSTest {
  name = "systemd-hardening";

  nodes.machine =
    { config, lib, ... }:
    {
      imports = [ self.nixosModules.node-exporter ];
      system.stateVersion = "25.11";
      users.groups.hass = { };
      users.users.hass = {
        isSystemUser = true;
        group = "hass";
        home = configDir;
        createHome = true;
      };
      systemd.tmpfiles.rules = [ "f ${passwordFile} 0400 root root - ${password}" ];
      networking = {
        hostId = "74697461";
        nftables.enable = true; # The Incus module requires this even without guests.
      };
      boot = {
        supportedFilesystems = [ "zfs" ];
        kernelModules = [ "zfs" ];
        zfs.forceImportRoot = false;
      };
      virtualisation = {
        memorySize = 2048;
        emptyDiskImages = [ 256 ];
        incus = {
          enable = true;
          package = incusPackage;
        };
      };
      environment.systemPackages = [ config.boot.zfs.package ];

      systemd.services = lib.mkMerge [
        (import ../../machines/titan/_local-oneshots.nix {
          inherit lib pkgs incusPackage;
          inherit (config.services.imperium.nodeExporter) textfileDirectory;
          zfsPackage = config.boot.zfs.package;
          clientCert = cert;
        })
        {
          ha-secrets-init = import ../../machines/cerberus/_ha-secrets-init.nix {
            inherit
              lib
              pkgs
              configDir
              passwordFile
              ;
          };
          # Same dependency and identity as the consumer, without building HA.
          home-assistant = {
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              User = "hass";
            };
            script = ''
              ${lib.getExe pkgs.gnugrep} -Fxq 'db_url: "postgresql://hass:${password}@localhost/hass"' ${configDir}/secrets.yaml
            '';
          };
          zfs-import-tank = {
            requires = [ "dev-vdb.device" ];
            after = [ "dev-vdb.device" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            path = [ config.boot.zfs.package ];
            script = ''
              zpool create -O mountpoint=none tank /dev/vdb
              zpool sync tank
            '';
          };
          zpool-capacity = {
            wantedBy = [ "multi-user.target" ];
            requires = [ "zfs-import-tank.service" ];
          };
          fixture-certificate = {
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = ''
              ${lib.getExe pkgs.openssl} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
                -noenc -subj /CN=fixture -keyout /dev/null -out ${cert}
            '';
          };
          incus-ui-client = {
            requires = [ "fixture-certificate.service" ];
            after = [ "fixture-certificate.service" ];
          };
        }
      ];
      systemd.timers.zpool-capacity.wantedBy = lib.mkForce [ ];
    };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.machine.services.imperium.nodeExporter) port textfileDirectory;
      metrics = "${textfileDirectory}/zpool-tank.prom";
    in
    ''
      import json

      ha_output = "${configDir}/secrets.yaml"
      metrics = "${metrics}"
      machine.start()
      machine.wait_for_unit("home-assistant.service")
      machine.wait_for_unit("incus-ui-client.service")
      machine.wait_until_succeeds(f"test -s {metrics}")

      assert machine.succeed(f"stat -c '%U:%G %a' {ha_output}").strip() == "hass:hass 600"
      allocated, size = machine.succeed("zpool list -Hp -o allocated,size tank").split()
      expected = [
          f'titan_zpool_allocated_bytes{{zpool="tank"}} {allocated}',
          f'titan_zpool_size_bytes{{zpool="tank"}} {size}',
      ]
      assert machine.succeed(f"cat {metrics}").splitlines() == expected
      machine.wait_for_open_port(${toString port})
      scraped = machine.succeed("${pkgs.curl}/bin/curl -fsS http://127.0.0.1:${toString port}/metrics").splitlines()
      scraped_metrics = dict(line.split() for line in scraped if line.startswith("titan_zpool_"))
      assert float(scraped_metrics['titan_zpool_allocated_bytes{zpool="tank"}']) == int(allocated)
      assert float(scraped_metrics['titan_zpool_size_bytes{zpool="tank"}']) == int(size)
      fingerprint = machine.succeed(
          "${pkgs.openssl}/bin/openssl x509 -in ${cert} -outform DER | sha256sum"
      ).split()[0]
      trust_list = "incus query local:/1.0/certificates"
      trusted = machine.succeed(trust_list)
      assert trusted.count(f"/1.0/certificates/{fingerprint}") == 1, trusted
      entry = json.loads(machine.succeed(f"incus query local:/1.0/certificates/{fingerprint}"))
      assert entry["name"] == "titan-break-glass"
      machine.succeed("systemctl restart incus-ui-client.service")
      assert machine.succeed(trust_list) == trusted

      # systemd's unsigned threshold is in tenths of its displayed score.
      for unit, ceiling in (("ha-secrets-init", 18), ("zpool-capacity", 24), ("incus-ui-client", 21)):
          analysis = machine.succeed(
              f"systemd-analyze security --offline=yes --threshold={ceiling} /etc/systemd/system/{unit}.service"
          )
          print(analysis.strip().splitlines()[-1])
          machine.fail(f"journalctl -b -u {unit} | grep -Ei 'EPERM|EACCES|SIGSYS|226/NAMESPACE|permission denied'")

      for unit, remove_input, read_output in (
          ("ha-secrets-init", "rm ${passwordFile}", f"stat -c '%U:%G %a' {ha_output}; cat {ha_output}"),
          ("zpool-capacity", "zpool export tank", f"cat {metrics}"),
          ("incus-ui-client", "rm ${cert}", trust_list),
      ):
          previous = machine.succeed(read_output)
          machine.succeed(remove_input)
          machine.fail(f"systemctl restart {unit}.service")
          assert machine.succeed(read_output) == previous
    '';
}
