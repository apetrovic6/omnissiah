# Orca's server (github.com/stablyai/orca, HOM-216) in an OpenRig guest, as its own
# user: Orca writes hooks into the Claude, Codex and Gemini settings of the user it
# runs as, and OpenRig manages rig's. It uses the instance's forge account and
# Claude token. docs/manual.md "Orca (HOM-216)"; checks.orca-guest.
{
  orca,
  claudeEnv,
  forgejoToken,
  fjLogin,
  rules,
  tools,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.imperium.openrigGuest.orca;
  home = "/home/orca";
  run = "/run/orca";
  rulesFile = pkgs.writeText "orca-rules.md" rules;
in
{
  config = lib.mkIf cfg.enable {
    users.users.orca = {
      isNormalUser = true;
      uid = 1001;
      inherit home;
      packages = [ orca ] ++ tools;
    };

    environment.etc."orca-bots".source = ./orca-bots;
    networking.firewall.allowedTCPPorts = [ cfg.port ];

    # The forge rules, for every Claude Code and Codex session Orca starts.
    systemd.tmpfiles.rules = [
      "d ${home}/.claude 0700 orca users -"
      "d ${home}/.codex 0700 orca users -"
      "L+ ${home}/.claude/CLAUDE.md - - - - ${rulesFile}"
      "L+ ${home}/.codex/AGENTS.md - - - - ${rulesFile}"
    ];

    # Copies of rig's secrets, which the units named here write at every boot.
    systemd.services.orca-secrets = {
      description = "Install the instance's secrets for orca";
      wantedBy = [ "multi-user.target" ];
      after = [
        "rig-secrets.service"
        "rig-claude-token.service"
        "rig-forgejo-key.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        install -d -m 0700 -o orca -g users ${run} ${home}/.ssh
        put() {
          if [ -s "$1" ]; then install -m 0600 -o orca -g users "$1" "$2"; else rm -f "$2"; fi
        }
        put ${claudeEnv} ${run}/claude.env
        put ${forgejoToken} ${run}/forgejo-token
        put /home/rig/.ssh/forgejo_ed25519 ${home}/.ssh/forgejo_ed25519
      '';
    };

    systemd.services.orca-server = {
      description = "Orca server";
      wantedBy = [ "multi-user.target" ];
      requires = [ "orca-secrets.service" ];
      wants = [ "network-online.target" ];
      after = [
        "orca-secrets.service"
        "network-online.target"
      ];
      environment = {
        HOME = home;
        SHELL = lib.getExe pkgs.bashInteractive;
        XDG_RUNTIME_DIR = "/run/orca-server";
        DO_NOT_TRACK = "1";
        ORCA_TELEMETRY_DISABLED = "1";
        RIG_FORGEJO_TOKEN_FILE = "${run}/forgejo-token";
        PATH = lib.mkForce "/etc/profiles/per-user/orca/bin:/run/wrappers/bin:/run/current-system/sw/bin";
      };
      serviceConfig = {
        User = "orca";
        Group = "users";
        WorkingDirectory = home;
        RuntimeDirectory = "orca-server";
        RuntimeDirectoryMode = "0700";
        EnvironmentFile = "-${run}/claude.env";
        ExecStartPre = "-${lib.getExe fjLogin}";
        # Pairing links are secrets: never print one to the journal.
        ExecStart = lib.escapeShellArgs [
          (lib.getExe' orca "orca-ide")
          "serve"
          "--bind"
          "0.0.0.0"
          "--port"
          cfg.port
          "--pairing-address"
          cfg.pairingAddress
          "--refuse-public"
          "--no-pairing"
        ];
        Restart = "on-failure";
        RestartSec = 10;
        # An agent out of memory must not take the server with it.
        OOMPolicy = "continue";
      };
    };
  };
}
