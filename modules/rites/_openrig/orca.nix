# Orca's server (github.com/stablyai/orca, HOM-216) in an OpenRig guest, as its own
# user: Orca writes hooks into the Claude, Codex and Gemini settings of the user it
# runs as, and OpenRig manages rig's. It uses the instance's forge account and
# Claude token. docs/manual.md "Orca (HOM-216)"; checks.orca-guest.
{
  orca,
  omp,
  agy,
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
  bots = lib.mapAttrs (
    name: bot:
    bot
    // {
      soul = pkgs.writeText "orca-${name}.md" (
        builtins.readFile bot.soul
        + lib.optionalString (cfg.workers != null) ("\n" + builtins.readFile cfg.workers)
      );
    }
  ) cfg.bots;
  declared = pkgs.writeText "orca-declared.json" (
    builtins.toJSON {
      inherit (cfg) repos;
      inherit bots;
    }
  );

  # omp (its workers' Qwen and DeepSeek), with the keys orca-secrets installs.
  ompKeys = pkgs.writeShellApplication {
    name = "omp";
    text = ''
      if [ -r ${run}/qwen-key ]; then ALIBABA_TOKEN_PLAN_API_KEY=$(< ${run}/qwen-key); export ALIBABA_TOKEN_PLAN_API_KEY; fi
      if [ -r ${run}/deepseek-key ]; then DEEPSEEK_API_KEY=$(< ${run}/deepseek-key); export DEEPSEEK_API_KEY; fi
      exec ${lib.getExe' omp "omp"} "$@"
    '';
  };
  ompConfig = (pkgs.formats.yaml { }).generate "omp-config.yml" {
    startup = {
      quiet = true;
      enableTelemetry = false;
      setupWizard = false;
    };
    modelRoles.default = "alibaba-token-plan/qwen4-max";
  };

  # Orca saves a bot's tool logins only in a keyring. This one unlocks itself with a key
  # next to it, so it protects no more than the file modes do.
  withKeyring = pkgs.writeShellApplication {
    name = "orca-with-keyring";
    runtimeInputs = [ pkgs.gnome-keyring ];
    text = ''
      key="$HOME/.local/share/orca-keyring.key"
      if [ ! -s "$key" ]; then
        mkdir -p "$(dirname "$key")"
        (umask 077; head -c 32 /dev/urandom | base64 -w0 > "$key")
      fi
      gnome-keyring-daemon --unlock --components=secrets < "$key" > /dev/null
      exec "$@"
    '';
  };

  # Sets up what the instance declares. Safe to run again at any time. Only the app can
  # create a bot, so a missing one is reported; orca-apply.path runs this again when its
  # folder appears.
  apply = pkgs.writeShellApplication {
    name = "orca-apply";
    runtimeInputs = [
      orca
      pkgs.diffutils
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

      while read -r bot; do
        get() { jq -r "$1" <<< "$bot"; }
        name=$(get .key)
        dir=
        for json in "$HOME"/.orca/bots/*/bot.json; do
          if [ -e "$json" ] && [ "$(jq -r .name "$json")" = "$name" ]; then dir=$(dirname "$json"); fi
        done
        if [ -z "$dir" ]; then
          echo "MISSING: create the bot $name in the Orca app, on this server"
          continue
        fi

        soul=$(get .value.soul)
        if ! cmp -s "$soul" "$dir/SOUL.md"; then
          if [ -e "$dir/SOUL.md" ]; then cp "$dir/SOUL.md" "$dir/SOUL.md.before"; fi
          install -m 0644 "$soul" "$dir/SOUL.md"
          echo "$name: new SOUL.md, the old one is SOUL.md.before"
        fi

        args=(--bot "$name" --agent "$(get .value.agent)")
        model=$(get '.value.model // ""')
        effort=$(get '.value.effort // ""')
        if [ -n "$model" ]; then args+=(--model "$model"); fi
        if [ -n "$effort" ]; then args+=(--effort "$effort"); fi
        if ! orca-ide bot set "''${args[@]}" < /dev/null; then
          fail "set $name's agent"
          continue
        fi

        tools=$(orca-ide bot tools --bot "$name" --json < /dev/null) || fail "list $name's tools"
        while IFS=$'\t' read -r tool url; do
          if jq -e --arg u "$url" '.result.own | tostring | contains($u)' <<< "$tools" > /dev/null; then continue; fi
          if orca-ide bot tools add "$url" --name "$tool" --bot "$name" < /dev/null > /dev/null; then
            echo "SIGN IN: orca-ide bot tools connect $tool --bot $name"
          else
            fail "add $tool to $name"
          fi
        done < <(get '.value.tools | to_entries[] | [.key, .value] | @tsv')

        # A changed schedule is replaced, with its run history.
        while read -r schedule; do
          title="$name: $(jq -r .key <<< "$schedule")"
          cron=$(jq -r .value.cron <<< "$schedule")
          prompt=$(jq -r .value.prompt <<< "$schedule")
          current=$(orca-ide automations list --json < /dev/null |
            jq -c --arg t "$title" '[.result.automations[] | select(.name == $t)]') || { fail "list schedules"; continue; }
          if jq -e --arg c "$cron" --arg p "$prompt" \
            'length == 1 and .[0].rrule == $c and .[0].prompt == $p' <<< "$current" > /dev/null; then continue; fi
          for id in $(jq -r '.[].id' <<< "$current"); do orca-ide automations remove "$id" < /dev/null > /dev/null; done
          if orca-ide automations create --bot "$name" --name "$title" --trigger "$cron" \
            --timezone ${
              if config.time.timeZone == null then "UTC" else config.time.timeZone
            } --prompt "$prompt" < /dev/null > /dev/null; then
            echo "scheduled $title"
          else
            fail "schedule $title"
          fi
        done < <(get '.value.schedules | to_entries[] | @json')
      done < <(jq -c '.bots | to_entries[]' ${declared})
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
      packages = [
        orca
        ompKeys
        agy
      ]
      ++ tools;
    };

    networking.firewall.allowedTCPPorts = [ cfg.port ];

    # The forge rules, for every Claude Code and Codex session Orca starts.
    systemd.tmpfiles.rules = [
      "d ${home}/.claude 0700 orca users -"
      "d ${home}/.codex 0700 orca users -"
      "d ${home}/.orca 0700 orca users -"
      "d ${home}/.orca/bots 0700 orca users -"
      "d ${home}/.omp 0700 orca users -"
      "d ${home}/.omp/agent 0700 orca users -"
      "C ${home}/.omp/agent/config.yml 0600 orca users - ${ompConfig}"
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
        ImportCredential = [
          "orca-qwen-key"
          "orca-deepseek-key"
        ];
      };
      script = ''
        install -d -m 0700 -o orca -g users ${run} ${home}/.ssh
        put() {
          if [ -s "$1" ]; then install -m 0600 -o orca -g users "$1" "$2"; else rm -f "$2"; fi
        }
        put ${claudeEnv} ${run}/claude.env
        put "''${CREDENTIALS_DIRECTORY:-}/orca-qwen-key" ${run}/qwen-key
        put "''${CREDENTIALS_DIRECTORY:-}/orca-deepseek-key" ${run}/deepseek-key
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
        ExecStart = lib.escapeShellArgs ([
          (lib.getExe' pkgs.dbus "dbus-run-session")
          "--config-file=${pkgs.dbus}/share/dbus-1/session.conf"
          "--"
          (lib.getExe withKeyring)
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
        ]);
        Restart = "on-failure";
        RestartSec = 10;
        # An agent out of memory must not take the server with it.
        OOMPolicy = "continue";
      };
    };
  };
}
