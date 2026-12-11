# Daily audit of who can write where on the forge (docs/manual.md "Forge write-access audit").
#
# Forgejo 15 lets a plain code writer rename a protected default branch: the protection rule follows the
# rename, the old name is free, and the writer can recreate it unprotected (reproduced live on 15.0.12,
# reported privately upstream). Nothing on this forge is exposed today, because no account other than
# manjo can write to a repository it does not own: the bots are read-only collaborators and send fork pull
# requests. This keeps it that way. forge-collab-audit lists every collaborator at write or above, every
# organisation team that grants write (owners teams included), and every site administrator, and exits 1
# when one is not in `allow` below. The unit then stays failed and ForgeWriteAuditFailed pages
# (modules/taghmata/nixidy/apps/augur/prometheus-stack/forge-collab-audit-alerts.nix); the journal lists
# each `UNEXPECTED WRITER`. A token that is revoked, expired or missing a scope fails the same way, so a
# broken audit is never mistaken for a clean one.
#
# The token: as manjo (it must be a site administrator's, or it cannot see every repository), forge ->
# Settings -> Applications -> Generate New Token, name `forge-collab-audit`, scopes read:admin,
# read:organization, read:repository and read:user, nothing else. Store it with the clipboard, once:
#   wl-paste | clan vars set cerberus forge-collab-audit/token
# It reaches the unit through LoadCredential only, and the unit can reach nothing but the local forge.
{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  generatorName = "forge-collab-audit";
  audit = self.packages.${pkgs.stdenv.hostPlatform.system}.forge-collab-audit;

  # Expected writers: a bare login everywhere (and as a site admin), owner/name:login on one repository.
  # Before adding someone who is not an administrator to a repository whose protected branch CI trusts, read
  # the header: a writer there can take over that branch.
  allow = [ "manjo" ];
in
{
  clan.core.vars.generators.${generatorName} = {
    prompts.token = {
      description = "manjo's read-only Forgejo token for the write-access audit (scopes read:admin, read:organization, read:repository, read:user)";
      type = "hidden";
    };
    files.token = {
      secret = true;
      mode = "0400";
    };
    runtimeInputs = [ pkgs.coreutils ];
    script = ''
      token="$(tr -d '\r\n' < "$prompts/token")"
      case "$token" in
        *[!0-9a-f]*|"") echo "not a Forgejo token (expected 40 lowercase hex characters)" >&2; exit 1 ;;
      esac
      if [ "''${#token}" -ne 40 ]; then
        echo "not a Forgejo token (expected 40 lowercase hex characters)" >&2
        exit 1
      fi
      printf '%s' "$token" > "$out/token"
    '';
  };

  systemd.services.forge-collab-audit = {
    description = "Audit write access on the forge";
    after = [ "forgejo.service" ];

    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      LoadCredential = [ "token:${config.clan.core.vars.generators.${generatorName}.files.token.path}" ];
      ExecStart = lib.escapeShellArgs (
        [
          (lib.getExe audit)
          "-forge"
          "http://127.0.0.1:${toString config.services.imperium.forgejo.port}"
          "-token-file"
          "%d/token"
        ]
        ++ lib.concatMap (a: [
          "-allow"
          a
        ]) allow
      );

      # Read-only API calls to the forge on loopback and nothing else.
      IPAddressDeny = "any";
      IPAddressAllow = "localhost";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      CapabilityBoundingSet = "";
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [
        "@system-service"
        "~@privileged"
      ];
    };
  };

  systemd.timers.forge-collab-audit = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      # Also shortly after every deploy that changes the unit and every boot, so the timer's last trigger
      # (ForgeWriteAuditStale) is never the 0 of a timer that has not fired yet.
      OnActiveSec = "5min";
      Persistent = true;
      RandomizedDelaySec = "30min";
    };
  };
}
