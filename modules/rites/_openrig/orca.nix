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
  declared = pkgs.writeText "orca-declared.json" (builtins.toJSON { inherit (cfg) repos bots; });

  # Sets up what the instance declares. Safe to run again at any time. Only the app can
  # create a bot, so a missing one is reported; orca-apply.path runs this again when its
  # folder appears.
  apply = pkgs.writeShellApplication {
    name = "orca-apply";
    runtimeInputs = [
      orca
      pkgs.git
      pkgs.jq
      pkgs.openssh
    ];
    text = ''
      failed=0
      fail() { echo "FAILED: $*"; failed=1; }

      for _ in $(seq 60); do
        if orca-ide status 2>/dev/null | grep -q 'runtimeReachable: true'; then break; fi
        sleep 5
      done

      known=$(orca-ide repo list) || fail "orca-ide repo list"
      while IFS=$'\t' read -r name url; do
        dir="$HOME/$name"
        if [ ! -e "$dir" ] && ! git clone --quiet "$url" "$dir"; then
          fail "clone $url"
          continue
        fi
        if ! grep -qE "[[:space:]]$dir\$" <<< "$known"; then
          if orca-ide repo add --path "$dir" > /dev/null; then echo "added project $name"; else fail "add project $name"; fi
        fi
      done < <(jq -r '.repos | to_entries[] | [.key, .value] | @tsv' ${declared})

      while IFS=$'\t' read -r name agent model effort soul; do
        dir=
        for json in "$HOME"/.orca/bots/*/bot.json; do
          if [ -e "$json" ] && [ "$(jq -r .name "$json")" = "$name" ]; then dir=$(dirname "$json"); fi
        done
        if [ -z "$dir" ]; then
          echo "MISSING: create the bot $name in the Orca app, on this server"
          continue
        fi
        if ! cmp -s "$soul" "$dir/SOUL.md"; then
          if [ -e "$dir/SOUL.md" ]; then cp "$dir/SOUL.md" "$dir/SOUL.md.before"; fi
          install -m 0644 "$soul" "$dir/SOUL.md"
          echo "$name: new SOUL.md, the old one is SOUL.md.before"
        fi
        args=(--bot "$name" --agent "$agent")
        if [ "$model" != - ]; then args+=(--model "$model"); fi
        if [ "$effort" != - ]; then args+=(--effort "$effort"); fi
        orca-ide bot set "''${args[@]}" || fail "set $name's agent"
      done < <(jq -r '.bots | to_entries[] | [.key, .value.agent, .value.model // "-", .value.effort // "-", .value.soul] | @tsv' ${declared})
      exit "$failed"
    '';
  };
in
{
  config = lib.mkIf cfg.enable {
    users.users.orca = {
      isNormalUser = true;
      uid = 1001;
      inherit home;
      packages = [ orca ] ++ tools;
    };

    networking.firewall.allowedTCPPorts = [ cfg.port ];

    # The forge rules, for every Claude Code and Codex session Orca starts.
    systemd.tmpfiles.rules = [
      "d ${home}/.claude 0700 orca users -"
      "d ${home}/.codex 0700 orca users -"
      "d ${home}/.orca 0700 orca users -"
      "d ${home}/.orca/bots 0700 orca users -"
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

    systemd.services.orca-apply = {
      description = "Set up Orca's declared projects and bots";
      wantedBy = [ "multi-user.target" ];
      after = [ "orca-server.service" ];
      environment = {
        inherit (config.systemd.services.orca-server.environment)
          HOME
          XDG_RUNTIME_DIR
          DO_NOT_TRACK
          ORCA_TELEMETRY_DISABLED
          ;
      };
      serviceConfig = {
        Type = "oneshot";
        User = "orca";
        Group = "users";
        WorkingDirectory = home;
        ExecStart = lib.getExe apply;
        # Every orca-ide call takes half a minute when stygies is busy.
        TimeoutStartSec = "20min";
      };
    };
    # A bot created in the app gets its text without a restart.
    systemd.paths.orca-apply = {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = "${home}/.orca/bots";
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
