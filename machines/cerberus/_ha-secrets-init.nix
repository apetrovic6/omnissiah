{
  lib,
  pkgs,
  configDir,
  passwordFile,
  sopsSystemdActivation ? false,
}:
let
  hardening = import ../../modules/rites/_systemd-hardening.nix;
  prerequisites = [
    "systemd-tmpfiles-setup.service"
  ]
  ++ lib.optional sopsSystemdActivation "sops-install-secrets.service";
in
{
  description = "Write Home Assistant secrets.yaml";
  before = [ "home-assistant.service" ];
  wantedBy = [ "home-assistant.service" ];
  wants = prerequisites;
  after = prerequisites;
  unitConfig.RequiresMountsFor = [ configDir ];
  serviceConfig = hardening.default // {
    Type = "oneshot";
    RemainAfterExit = true;
    User = "hass";
    Group = "hass";
    UMask = "0077";
    LoadCredential = [ "db-password:${passwordFile}" ];
    ReadWritePaths = [ configDir ];
    PrivateDevices = true;
    RestrictAddressFamilies = [ "AF_UNIX" ];
    SystemCallFilter = [ "@system-service" ];
    MemoryDenyWriteExecute = true;
  };
  path = [ pkgs.coreutils ];
  script = ''
    set -eu
    dir=${lib.escapeShellArg configDir}
    password=$(cat "$CREDENTIALS_DIRECTORY/db-password")
    tmp=$(mktemp "$dir/.secrets.yaml.XXXXXXXX")
    trap 'rm -f -- "$tmp"' EXIT
    printf 'db_url: "postgresql://hass:%s@localhost/hass"\n' "$password" > "$tmp"
    mv -fT -- "$tmp" "$dir/secrets.yaml"
    trap - EXIT
  '';
}
