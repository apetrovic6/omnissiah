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
      credential = "journal-auth.conf";
      stateDir = "/var/lib/fluent-bit";
      start = pkgs.writeShellScript "start-journal-fluent-bit" ''
        if ! { read -r section && read -r header; } < "$CREDENTIALS_DIRECTORY/${credential}" ||
           [[ $section != '[Upload]' || $header != 'Header=Authorization: Basic '?* ]]; then
          echo "Invalid journal shipping credential" >&2
          exit 1
        fi
        export JOURNAL_BASIC_AUTH="''${header#Header=Authorization: Basic }"
        exec ${lib.getExe config.services.fluent-bit.package} --config ${config.services.fluent-bit.configurationFile}
      '';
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
              restartUnits = [ "fluent-bit.service" ];
            };
          };
          script = generator.script + ''
            basic="$(printf '%s:%s' ${lib.escapeShellArg machine} "$password" | base64 -w0)"
            printf '[Upload]\nHeader=Authorization: Basic %s\n' "$basic" > "$out/${credential}"
          '';
        };

        services.fluent-bit = {
          enable = true;
          # The systemd input has no system-only flag or field-size setting.
          # The HTTP output also drops 401s by default, losing logs during rotation.
          package = pkgs.fluent-bit.overrideAttrs (old: {
            patches = (old.patches or [ ]) ++ [ ./_fluent-bit-journal.patch ];
          });
          settings = {
            service = {
              log_level = "warn";
              "storage.path" = "${stateDir}/chunks";
              "storage.sync" = "full";
              "storage.max_chunks_up" = 8;
              "storage.backlog.mem_limit" = "8M";
            };
            pipeline.inputs = [
              {
                name = "systemd";
                tag = "journal";
                # No Path: read both runtime and persistent local system journals.
                read_from_tail = false;
                strip_underscores = false;
                db = "${stateDir}/journal.db";
                "db.sync" = "full";
                "storage.type" = "filesystem";
                mem_buf_limit = "4M";
              }
            ];
            pipeline.outputs = [
              (
                {
                  name = "http";
                  match = "journal";
                  host = if relayed then offsite.peerAddress machine else shipping.host;
                  port = if relayed then shipping.relayPort else 443;
                  tls = !relayed;
                  uri = shipping.jsonlinePath;
                  format = "json_lines";
                  json_date_key = "date";
                  json_date_format = "iso8601";
                  header = [
                    "Authorization Basic \${JOURNAL_BASIC_AUTH}"
                    "VL-Msg-Field MESSAGE"
                    "VL-Time-Field date"
                    "VL-Stream-Fields _HOSTNAME,_SYSTEMD_UNIT"
                  ];
                  log_response_payload = false;
                  retry_limit = "no_limits";
                  "storage.total_limit_size" = "256M";
                  workers = 1;
                }
                // lib.optionalAttrs (!relayed) {
                  "tls.ca_file" = "/etc/ssl/certs/ca-certificates.crt";
                  "tls.verify" = true;
                  "tls.verify_hostname" = true;
                }
              )
            ];
          };
        };
        systemd.services.fluent-bit = {
          # DynamicUser state is backed by /var/lib/private, already persisted
          # on ryza. Both workstations persist all of /var/lib.
          unitConfig.RequiresMountsFor = [ "/var/lib/private" ];
          serviceConfig = {
            ExecStart = lib.mkForce "${start}";
            RestartSec = "10s";
            StateDirectory = "fluent-bit";
            StateDirectoryMode = "0700";
            LoadCredential = [
              "${credential}:${config.clan.core.vars.generators.${shipping.generator}.files.${credential}.path}"
            ];
          };
        };
      };
    };
}
