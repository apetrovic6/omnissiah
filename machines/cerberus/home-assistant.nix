# Home Assistant, with its recorder on the local PostgreSQL.
{
  self,
  lib,
  config,
  pkgs,
  ...
}:
let
  inherit (self.lib) mkRevProxyVHost mkDomain;
  stoppedCopy = import ../../modules/rites/_stopped-copy.nix { inherit pkgs; };
  hassStaging = "/var/lib/hass-backup-staging";
  # Rebuilt by Home Assistant by itself (Python deps, caches, TTS output, logs):
  # rsync excludes, anchored at /var/lib/hass.
  hassRebuilt = [
    "/deps"
    "/.cache"
    "/tts"
    "/*.log*"
  ];
in
{
  # pyipp (Home Assistant's IPP printer integration): its test helper aresponses
  # still brings in pytest-asyncio 0.26, which doesn't load under pytest 9.2. Run
  # the tests with pytest 9.1, as nixpkgs does for aresponses itself. Drop this
  # once nixpkgs' pyipp builds again.
  nixpkgs.overlays = [
    (_final: prev: {
      pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
        (pyFinal: pyPrev: {
          pyipp = pyPrev.pyipp.override { pytestCheckHook = pyFinal.pytest9_1CheckHook; };
        })
      ];
    })
  ];

  # In the nightly borg backup (modules/stc/borgbackup.nix, docs/manual.md "Backups"). Its
  # .storage JSON is only consistent at rest, so `stopped-copy` stops Home
  # Assistant, copies /var/lib/hass into /var/lib/hass-backup-staging (seconds;
  # it is ~11 MB), and starts it again, also after a failure or a timeout
  # (modules/rites/_stopped-copy.nix). The backup reads the copy, so a slow or
  # stalled NAS never keeps Home Assistant down. The post-backup start is a last
  # resort for a pre-backup command killed outright; on a running service it does
  # nothing. The recorder is in PostgreSQL, which has its own nightly pg_dump.
  # Restore: docs/manual.md "Backups" > "Restore drill".
  clan.core.state.hass = {
    folders = [ hassStaging ];
    preBackupScript = ''
      ${stoppedCopy}/bin/stopped-copy home-assistant.service /var/lib/hass ${hassStaging} \
        ${lib.concatMapStringsSep " " (p: "--exclude=${lib.escapeShellArg p}") hassRebuilt}
    '';
    postBackupScript = ''
      ${config.systemd.package}/bin/systemctl start home-assistant.service
    '';
  };

  # The PostgreSQL var uses an alphanumeric password so it can go in the recorder URL.
  systemd.services.ha-secrets-init = import ./_ha-secrets-init.nix {
    inherit lib pkgs;
    inherit (config.services.home-assistant) configDir;
    passwordFile = config.clan.core.vars.generators."postgresql-hass".files.password.path;
    sopsSystemdActivation = config.sops.useSystemdActivation or false;
  };

  # Home Assistant moved `http:` from YAML into .storage/http (yaml_migration_done) and
  # ignores the YAML block from then on: `server_host` below changed nothing (it kept
  # listening on 0.0.0.0). Copy the bind address and port from this config into the
  # stored settings before every start, so this file stays the source of truth. A
  # fresh install has no .storage/http yet and migrates the YAML itself.
  systemd.services.home-assistant.preStart = lib.mkAfter (
    let
      inherit (config.services.home-assistant.config) http;
      stored = "${config.services.home-assistant.configDir}/.storage/http";
    in
    ''
      if [ -f ${stored} ]; then
        ${lib.getExe pkgs.jq} \
          --argjson host ${lib.escapeShellArg (builtins.toJSON http.server_host)} \
          --argjson port ${toString http.server_port} \
          '.data.stable.server_host = $host | .data.stable.server_port = $port' \
          ${stored} > ${stored}.nixos
        chmod 0600 ${stored}.nixos
        mv ${stored}.nixos ${stored}
      fi
    ''
  );

  services.home-assistant =
    let
      yaml = pkgs.formats.yaml { };
    in
    {
      enable = true;

      extraPackages =
        ps: with ps; [
          psycopg2
          pyipp
          hassil
          home-assistant-intents
          pyturbojpeg
          mutagen
          pymicro-vad
          pyspeex-noise
          habluetooth
          home-assistant-bluetooth
        ];

      # stream/cloud/go2rtc/mobile_app/camera omitted — stream fails on numpy 2.4.x double-load
      # (nixpkgs packaging issue: av bundled with HA is built against numpy ≤2.3).
      # default_config will log errors for those at startup but HA runs fine for everything else.
      extraComponents = [
        "analytics"
        "google_translate"
        "met"
        "shopping_list"
        # Recommended for fast zlib compression
        # https://www.home-assistant.io/integrations/isal
        "isal"
        "ffmpeg"
        "bluetooth"
        "bluetooth_le_tracker"
        "mobile_app"
      ];

      configDir = "/var/lib/hass";
      configWritable = false;

      config = {
        http = {
          server_host = [
            "127.0.0.1"
            "::1"
          ];
          server_port = 8123;
          use_x_forwarded_for = true;
          trusted_proxies = [
            "127.0.0.1"
            "::1"
          ];
        };

        mobile_app = { };
        recorder = {
          db_url = "!secret db_url";
          purge_keep_days = 7;
        };

        # Today's energy per device, for the Glance Homelab Power card
        # (apps/augur/glances/_config/homelab.nix). HA names each meter's
        # entity after its `name`, slugified, not after its key: "cerberus
        # energy today" is sensor.cerberus_energy_today. Glance derives the same
        # id from this config (apps/augur/glances/default.nix, haSlug) and
        # looks meters up by key, so renaming here needs no change there.
        # Each meter follows a smart plug's lifetime kWh counter and resets at
        # local midnight (time_zone below); HA restores it across restarts.
        # The first day after this is deployed only counts from then.
        utility_meter =
          lib.mapAttrs'
            (
              key: meter:
              lib.nameValuePair "${key}_energy_daily" {
                inherit (meter) name source;
                cycle = "daily";
              }
            )
            {
              ugala_bugala = {
                name = "cerberus energy today";
                source = "sensor.ugala_bugala_energy";
              };
              asus_nuc = {
                name = "pve2 (Asus NUC) energy today";
                source = "sensor.asus_nuc_energy_2";
              };
              beelink_lucija = {
                name = "Beelink Lucija energy today";
                source = "sensor.beelink_lucija_energy";
              };
              synology = {
                name = "Synology NAS energy today";
                source = "sensor.synology_energy";
              };
              desktop_ante = {
                name = "Desktop (Ante) energy today";
                source = "sensor.desktop_ante_energy";
              };
            };

        homeassistant = {
          name = "Home";
          unit_system = "metric";
          time_zone = "Europe/Zagreb";
          temperature_unit = "C";
        };

        automation = [
          {
            alias = "Turn on lamp on sunset";
            description = "";
            mode = "single";
            triggers = [
              {
                trigger = "time";
                at = "21:00:00";
                weekday = [
                  "mon"
                  "tue"
                  "wed"
                  "thu"
                  "fri"
                  "sat"
                  "sun"
                ];
              }
            ];
            conditions = [ ];
            actions = [
              {
                type = "turn_on";
                device_id = "aec38ac4e11c2de001daeb6a1c9d7ca2";
                entity_id = "bd1206a71a6b20abb3d7ad3be3ef5698";
                domain = "light";
                brightness_pct = 15;
              }
            ];
          }

          {
            alias = "Turn off lamp before sleep";
            description = "";
            mode = "single";
            triggers = [
              {
                trigger = "time";
                at = "23:30:00";
                weekday = [
                  "mon"
                  "tue"
                  "wed"
                  "thu"
                  "fri"
                  "sat"
                  "sun"
                ];
              }
            ];
            conditions = [ ];
            actions = [
              {
                type = "turn_off";
                device_id = "aec38ac4e11c2de001daeb6a1c9d7ca2";
                entity_id = "bd1206a71a6b20abb3d7ad3be3ef5698";
                domain = "light";
                metadata.secondary = false;
              }
            ];
          }
        ];
      };
    };

  services.caddy.virtualHosts = {
    "${mkDomain "ha"}" = {
      extraConfig = mkRevProxyVHost { port = 8123; };
    };
  };

  # A tile on the Glance Services page (modules/rites/dashboard.nix). No di: icon.
  imperium.dashboard.home-assistant = {
    category = "utils";
    description = "Home automation";
    checkUrl = "https://ha.${self.lib.lab.domain}/manifest.json";
    title = "Home Assistant";
    url = "https://ha.${self.lib.lab.domain}";
    icon = "sh:home-assistant";
  };
}
