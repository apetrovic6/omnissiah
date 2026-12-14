{ self, ... }:
let
  shipping = import ../cartographa/_journal-shipping.nix;
in
{
  flake.nixosModules.log-shipping =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.imperium.logShipping;
      machine = config.networking.hostName;
      offsite = import ../cartographa/_offsite-monitoring.nix { inherit lib; };
      relayed = offsite.enableHosts && offsite.controllers ? ${machine};
      unit = "systemd-journal-upload";
      credential = "journal-auth.conf";
      generator =
        (self.lib.mkSopsGenerators pkgs {
          ${shipping.generator} = {
            inherit (shipping) namespace;
            secretName = shipping.secretName machine;
            file = shipping.clusterFile;
            random.password = "-hex 32";
            data.password = "$password";
          };
        }).${shipping.generator};
    in
    {
      options.services.imperium.logShipping.enable =
        lib.mkEnableOption "VictoriaLogs system journal shipping";

      config = lib.mkIf cfg.enable {
        clan.core.vars.generators.${shipping.generator} = generator // {
          share = false;
          files = generator.files // {
            ${credential} = {
              secret = true;
              mode = "0400";
              restartUnits = [ "${unit}.service" ];
            };
          };
          script = generator.script + ''
            basic="$(printf '%s:%s' ${lib.escapeShellArg machine} "$password" | base64 -w0)"
            printf '[Upload]\nHeader=Authorization: Basic %s\n' "$basic" > "$out/${credential}"
          '';
        };

        services.journald.upload = {
          enable = true;
          settings.Upload = {
            # journal-upload appends /upload and defaults to port 19532 unless explicit.
            URL =
              if relayed then
                "http://[${offsite.peerAddress machine}]:${toString shipping.relayPort}${shipping.basePath}"
              else
                "https://${shipping.host}:443${shipping.basePath}";
            TrustedCertificateFile = "/etc/ssl/certs/ca-certificates.crt";
            # No TLS client certificate: auth is the Basic header above. Unset,
            # journal-upload loads /etc/ssl/certs/journal-upload.pem and exits
            # when it's missing (every host, 2026-12-14); "-" disables it.
            ServerKeyFile = "-";
            ServerCertificateFile = "-";
            NetworkTimeoutSec = "30min";
          };
        };
        systemd.services.${unit} = {
          # Ryza already persists both the logical path and its DynamicUser backing directory.
          unitConfig.RequiresMountsFor = [
            "/var/lib/systemd"
            "/var/lib/private"
          ];
          serviceConfig = {
            ExecStart = [
              ""
              "${config.systemd.package}/lib/systemd/${unit} --system --save-state"
            ];
            RestartSec = lib.mkForce "30s";
            LoadCredential = [
              "${credential}:${config.clan.core.vars.generators.${shipping.generator}.files.${credential}.path}"
            ];
            BindReadOnlyPaths = [
              "%d/${credential}:/run/systemd/journal-upload.conf.d/90-auth.conf"
            ];
          };
        };
      };
    };
}
