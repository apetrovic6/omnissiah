# The OpenRig part of a guest (README "OpenRig"): the rig user, its tools, the
# store package, the daemon's user unit with what runs before it (version
# gate, mode belt, `rig config` settings, git excludes) and after it (the
# declared people), the secrets it gets from the VM's credentials, and tmux;
# the Forgejo rules in the package's culture file (overlay.nix, rules.nix),
# Claude Code's managed settings, the `fj` login and the seats' tools.
# openrig.nix adds the microVM, the network and the credentials;
# checks.openrig-guest boots this part alone.
#
#   import ./_openrig/guest.nix { inherit self; claudeEnv = "/run/rig/claude.env"; }
{ self, claudeEnv }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.services.imperium.openrigGuest;
  system = pkgs.stdenv.hostPlatform.system;
  llm = self.inputs.magos.inputs.llm-agents.packages.${system};
  magos = self.inputs.magos.packages.${system};
  # The live `starter` rig still names agent specs in the npm install (README
  # "OpenRig", migration), so it stays on disk, behind the store package.
  npmPrefix = "$HOME/.npm-global";
  # The daemon's home; OpenRig reads OPENRIG_HOME only under a supervisor and
  # the unit doesn't set it.
  home = "$HOME/.openrig";
  # A stable name for the profile's `rig`, which seat hooks prefer over the
  # node + bin-wrapper.js path the daemon records.
  rigBin = "/etc/profiles/per-user/rig/bin/rig";

  # rig-secrets writes it (README "OpenRig", Forgejo token): the instance
  # account's token, empty while it has none.
  forgejoToken = "${dirOf claudeEnv}/forgejo-token";
  # Where the units below keep what they need between starts.
  stateDir = "$HOME/.local/state/openrig-nix";
  # Settings openrig-apply-config could not apply at the last start.
  configFailed = "${stateDir}/config-failed";

  # The package with the Forgejo rules (and declared MCP servers) in its
  # shipped files (overlay.nix); `cfg.package` itself when neither applies.
  culture = lib.concatStringsSep "\n" (
    lib.optional cfg.forgejo.rules (
      import ./rules.nix { inherit lib; } {
        host = cfg.identity.forgeHost;
        inherit (cfg.identity) account;
        inherit (cfg.forgejo) integrationRef;
        fjLogin = cfg.forgejo.cli;
      }
    )
    ++ lib.optional (cfg.culture.extra != "") cfg.culture.extra
  );
  package = import ./overlay.nix { inherit lib pkgs; } {
    package = cfg.package;
    name = cfg.identity.account;
    inherit culture;
    inherit (cfg) mcpServers;
  };
  node = lib.getExe package.nodejs;
  rig = lib.getExe package;

  # README "OpenRig", rules. What every Claude Code process in the guest
  # reads as managed policy (2.1.334 reads /etc/claude-code on Linux; `claude
  # doctor` lists its rules as "managed policy settings"): the allowances
  # (the kernel's seats have no spec-level claude_permissions), the `gh`
  # deny, and the MCP servers OpenRig ships that the instance left out.
  # Absolute paths are `//…` in Claude Code's rules, and only Edit rules
  # cover file writes (doctor flags a Write rule).
  rigHome = config.users.users.rig.home;
  ref = cfg.forgejo.integrationRef;
  allow =
    lib.optionals cfg.allowances.rosters [ "Edit(/${rigHome}/.openrig/workspace/rosters/**)" ]
    ++ lib.optionals cfg.allowances.forgejoGit [
      "Bash(git status*)"
      "Bash(git diff*)"
      "Bash(git log*)"
      "Bash(git show*)"
      "Bash(git switch *)"
      "Bash(git add *)"
      "Bash(git commit *)"
      "Bash(git fetch*)"
      # AGit only: no other push.
      "Bash(git push origin HEAD:refs/for/${ref}*)"
      "Bash(fj whoami*)"
      "Bash(fj pr view*)"
      "Bash(fj pr status*)"
      "Bash(fj pr search*)"
      "Bash(fj pr comment *)"
      "Bash(fj pr edit *)"
    ]
    ++ cfg.allowances.extra;
  deny = lib.optionals cfg.forgejo.denyGh [
    "Bash(gh)"
    "Bash(gh *)"
  ];
  # What OpenRig 0.7.30 ships (pinned with the fragments in pins.json).
  upstreamMcpServers = [
    "exa"
    "context7"
  ];
  deniedMcp = lib.optionals (cfg.mcpServers != null) (
    map (serverName: { inherit serverName; }) (
      lib.subtractLists (lib.attrNames cfg.mcpServers) upstreamMcpServers
    )
  );
  managedSettings =
    lib.optionalAttrs (allow != [ ] || deny != [ ]) {
      permissions =
        lib.optionalAttrs (allow != [ ]) { inherit allow; }
        // lib.optionalAttrs (deny != [ ]) { inherit deny; };
    }
    // lib.optionalAttrs (deniedMcp != [ ]) { deniedMcpServers = deniedMcp; };

  # Logs `fj` in as the instance's account (README "OpenRig", rules), as
  # fj-login.nix does on the workstations: fj 0.7.0's add-token keeps an
  # existing login for the host ("key … already exists", exit 0), so a
  # rotated token needs the logout first. It reads the token from stdin,
  # never from the command line; it prints only its prompt. fj keeps the
  # login in ~/.local/share/forgejo-cli/keys.json (0600). No token (none
  # yet, or rig-secrets refused it) leaves fj as it is.
  forgeHost = cfg.identity.forgeHost;
  # The key fj files a login under: the host, without a scheme.
  forgeKey = lib.removePrefix "https://" (lib.removePrefix "http://" forgeHost);
  fjLogin = pkgs.writeShellApplication {
    name = "rig-fj-login";
    runtimeInputs = [ pkgs.forgejo-cli ];
    text = ''
      if [ ! -s ${forgejoToken} ]; then
        echo "rig-fj-login: no Forgejo token in ${forgejoToken}; fj left as it is"
        exit 0
      fi
      fj auth logout ${lib.escapeShellArg forgeKey}
      fj -H ${lib.escapeShellArg forgeHost} auth add-token < ${forgejoToken} > /dev/null
      echo "rig-fj-login: fj logged in to ${forgeKey} as ${cfg.identity.account}"
    '';
  };

  # Every `rig config` key Nix owns, with its value as `rig config set` takes
  # it (it parses booleans and numbers itself).
  declaredConfig =
    cfg.settings
    // {
      "provider.selected" = lib.concatStringsSep "," cfg.providers;
    }
    // lib.optionalAttrs (cfg.routerLine != null) {
      "skills.router_line.enabled" = cfg.routerLine;
    };
  configValue = v: if lib.isBool v then lib.boolToString v else toString v;
  setConfig = lib.concatStrings (
    lib.mapAttrsToList (
      key: value: "rig config set ${lib.escapeShellArg key} ${lib.escapeShellArg (configValue value)}\n"
    ) declaredConfig
  );
  setKeys = lib.concatStrings (
    lib.mapAttrsToList (
      key: value: "set_key ${lib.escapeShellArg key} ${lib.escapeShellArg (configValue value)}\n"
    ) declaredConfig
  );
  # Each declared key set in a throwaway home: an unknown key or a value
  # `rig config set` refuses fails the build, not the daemon's start.
  configCheck = pkgs.runCommand "openrig-config-check" { nativeBuildInputs = [ package ]; } ''
    export HOME=$TMPDIR/home
    mkdir -p "$HOME"
    ${setConfig}
    touch $out
  '';

  # ExecStartPre (README "OpenRig", settings): `rig config set` for each key
  # declared now, `rig config reset` for each one applied before and no
  # longer declared. The state file lists what Nix has set; it is written
  # before anything is touched with both lists, so a start that stops
  # half-way still resets the leftovers next time. Settings never keep the
  # daemon down (only the version gate does): a set or reset that fails
  # (config.json edited into a state OpenRig refuses, a pair rule) is logged,
  # written to config-failed, and openrig-reconcile then fails so it shows
  # in `systemctl --user --failed`; the next start tries again.
  applyConfig = pkgs.writeShellApplication {
    name = "openrig-apply-config";
    runtimeInputs = [
      package
      pkgs.coreutils
      pkgs.gnugrep
    ];
    text = ''
      # Build-time check: ${configCheck}
      state="${stateDir}/config-keys"
      failed="${configFailed}"
      mkdir -p "${stateDir}"
      declared=${lib.escapeShellArg (lib.concatLines (lib.attrNames declaredConfig))}
      old=""
      if [ -f "$state" ]; then
        old=$(cat "$state")
      fi
      record() {
        printf '%s\n' "$1" | grep -v '^$' | sort -u > "$state.tmp" || true
        mv "$state.tmp" "$state"
      }
      record "$old"$'\n'"$declared"

      errors=()
      # Resets that failed for a reason other than an unknown key: kept in
      # the state file, so the next start tries again.
      keep=()
      while IFS= read -r key; do
        if [ -z "$key" ] || printf '%s\n' "$declared" | grep -qxF -- "$key"; then
          continue
        fi
        # Never an empty or option-like key: a bare `rig config reset`
        # deletes the whole file.
        if ! printf '%s' "$key" | grep -Eqx '[a-z][A-Za-z0-9_.-]*'; then
          echo "openrig-apply-config: skipping '$key' in $state: not a config key" >&2
          continue
        fi
        if out=$(rig config reset "$key" 2>&1); then
          echo "$out"
        elif [[ $out == *"Unknown config key"* ]]; then
          # A key a newer OpenRig dropped: nothing reads it any more.
          echo "openrig-apply-config: $key is no longer an OpenRig setting; forgetting it" >&2
        else
          echo "$out" >&2
          errors+=("reset $key: $out")
          keep+=("$key")
        fi
      done <<< "$old"

      set_key() {
        local out
        if out=$(rig config set "$1" "$2" 2>&1); then
          echo "$out"
        else
          echo "$out" >&2
          errors+=("set $1: $out")
        fi
      }
      ${setKeys}

      if [ ''${#errors[@]} -gt 0 ]; then
        record "$declared"$'\n'"$(printf '%s\n' "''${keep[@]}")"
        {
          echo "$(date -Is) openrig-apply-config: the daemon started without these settings:"
          printf '  %s\n' "''${errors[@]}"
        } > "$failed.tmp"
        mv "$failed.tmp" "$failed"
        echo "openrig-apply-config: ''${#errors[@]} setting(s) not applied; see $failed" >&2
      else
        record "$declared"
        rm -f "$failed"
      fi
    '';
  };

  # ExecStartPre: the declared lines into git's global excludes, appended
  # where missing; nothing is removed or reordered.
  excludes = pkgs.writeText "openrig-git-excludes" (lib.concatLines cfg.gitExcludes);
  mergeGitExcludes = pkgs.writeShellApplication {
    name = "openrig-git-excludes";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
    ];
    text = ''
      file="''${XDG_CONFIG_HOME:-$HOME/.config}/git/ignore"
      mkdir -p "$(dirname "$file")"
      tmp="$file.openrig-nix.tmp"
      if [ -f "$file" ]; then
        cp "$file" "$tmp"
      else
        : > "$tmp"
      fi
      # A last line without its newline would run into the first appended.
      if [ -s "$tmp" ] && [ "$(tail -c1 "$tmp" | wc -l)" = 0 ]; then
        echo >> "$tmp"
      fi
      added=()
      while IFS= read -r line; do
        if [ -n "$line" ] && ! grep -qxF -- "$line" "$tmp"; then
          printf '%s\n' "$line" >> "$tmp"
          added+=("$line")
        fi
      done < ${excludes}
      if [ ''${#added[@]} -gt 0 ]; then
        mv "$tmp" "$file"
        echo "openrig-git-excludes: added ''${added[*]} to $file"
      else
        rm "$tmp"
      fi
    '';
  };

  # After each daemon start (README "OpenRig", people): a declared person who
  # is missing is added; one who exists gets only display name and delivery
  # class set, so bindings, subscriptions and availability stay as made in
  # the guest. Never `human add --replace`, and nobody undeclared is touched.
  reconcile = pkgs.writeShellApplication {
    name = "openrig-reconcile";
    runtimeInputs = [
      package
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      # The unit starts when the daemon's process has; wait (3 minutes at
      # most) until it answers its health check. `rig daemon status` exits 0
      # either way, so read what it says.
      ready() {
        local status
        status=$(rig daemon status 2> /dev/null) || return 1
        [[ $status == "Daemon running"* && $status != *UNHEALTHY* ]]
      }
      for _ in $(seq 90); do
        if ready; then
          break
        fi
        sleep 2
      done
      if ! ready; then
        echo "openrig-reconcile: the daemon isn't healthy after 3 minutes:" >&2
        rig daemon status >&2 || true
        exit 1
      fi

      people=$(rig gateway human list --json)
      human() {
        local id=$1 name=$2 class=$3 found
        found=$(jq -c --arg id "$id" '.humans[] | select(.entityId == $id)' <<< "$people")
        if [ -z "$found" ]; then
          echo "openrig-reconcile: adding $id"
          rig gateway human add "$id" --display-name "$name" --delivery-class "$class"
          return
        fi
        local was
        was=$(jq -r .displayName <<< "$found")
        if [ "$was" != "$name" ]; then
          echo "openrig-reconcile: $id display-name '$was' -> '$name'"
          rig gateway human set "$id" display-name "$name"
        fi
        was=$(jq -r .deliveryClass <<< "$found")
        if [ "$was" != "$class" ]; then
          echo "openrig-reconcile: $id delivery-class $was -> $class"
          rig gateway human set "$id" delivery-class "$class"
        fi
      }
      ${lib.concatStrings (
        lib.mapAttrsToList (
          id: h:
          "human ${
            lib.escapeShellArgs [
              id
              h.displayName
              h.deliveryClass
            ]
          }\n"
        ) cfg.humans
      )}
      ${lib.concatStrings (
        lib.mapAttrsToList (id: _: ''
          # Only when someone else is (or nobody is): with one person, they
          # are the default without a recorded choice.
          if [ "$(rig gateway default | jq -r '.default // ""')" != ${lib.escapeShellArg id} ]; then
            echo "openrig-reconcile: default person -> ${id}"
            rig gateway default ${lib.escapeShellArg id}
          fi
        '') (lib.filterAttrs (_: h: h.default) cfg.humans)
      )}

      # Fails, after the people, when the daemon started without some
      # declared settings (openrig-apply-config).
      if [ -e "${configFailed}" ]; then
        cat "${configFailed}" >&2
        exit 1
      fi
    '';
  };

  # An online copy of the database with the package's own better-sqlite3: it
  # includes uncheckpointed WAL content, and the guest has no sqlite3 CLI. A
  # normal open, not readonly: the daemon is stopped, and a readonly open of a
  # WAL database fails if its -shm is missing. Then retention: the newest
  # backup per from-version, for the 5 from-versions backed up last.
  backupScript = pkgs.writeText "openrig-backup.cjs" ''
    const fs = require("node:fs");
    const path = require("node:path");
    const Database = require(${builtins.toJSON package.betterSqlite3});
    const [db, dir, from, to] = process.argv.slice(2);
    const ts = new Date().toISOString().replace(/[-:]/g, "").replace(/\.\d+Z$/, "Z");
    const dest = path.join(dir, `''${from}-to-''${to}-''${ts}.sqlite`);
    (async () => {
      const src = new Database(db, { fileMustExist: true });
      await src.backup(dest + ".tmp");
      src.close();
      fs.renameSync(dest + ".tmp", dest);
      console.log(`backed up ''${db} to ''${dest}`);

      const re = /^(.+)-to-(.+)-(\d{8}T\d{6}Z)\.sqlite$/;
      const newest = new Map();
      const all = [];
      for (const name of fs.readdirSync(dir)) {
        const m = re.exec(name);
        if (!m) continue;
        all.push({ name, from: m[1], ts: m[3] });
        const best = newest.get(m[1]);
        if (!best || m[3] > best.ts) newest.set(m[1], { name, ts: m[3] });
      }
      const keep = new Set(
        [...newest.values()].sort((a, b) => (a.ts < b.ts ? 1 : -1)).slice(0, 5).map((b) => b.name),
      );
      keep.add(path.basename(dest));
      for (const b of all) {
        if (keep.has(b.name)) continue;
        fs.rmSync(path.join(dir, b.name), { force: true });
        console.log(`removed old backup ''${b.name}`);
      }
    })().catch((err) => {
      console.error(err);
      process.exit(1);
    });
  '';

  # README "OpenRig", upgrades. Migrations only go forward, so an older
  # package must not open a database a newer one has run on.
  versionGate = pkgs.writeShellApplication {
    name = "openrig-version-gate";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      home="${home}"
      record="$home/nix-version"
      new=${lib.escapeShellArg package.version}
      allow=${lib.escapeShellArg (toString cfg.allowDowngradeFrom)}
      old=""
      if [ -f "$record" ]; then
        old=$(tr -d '[:space:]' < "$record")
      fi
      if [ "$old" = "$new" ]; then
        exit 0
      fi
      if [ -n "$old" ] && [ "$(printf '%s\n%s\n' "$old" "$new" | sort -V | sed -n 1p)" = "$new" ]; then
        if [ "$old" != "$allow" ]; then
          cat >&2 <<EOF
      openrig-version-gate: refusing to start OpenRig $new: $home was last run by $old.
      Its database may carry migrations $new doesn't know. To go back on purpose
      (README "OpenRig", rollback): set allowDowngradeFrom = "$old" for this
      instance and deploy; with the daemon stopped, copy the newest
      $home/backups/nix/$new-to-$old-*.sqlite over openrig.sqlite and delete its
      -wal and -shm; then restart the VM.
      EOF
          exit 78
        fi
        echo "downgrade from $old to $new allowed by allowDowngradeFrom"
      fi
      if [ -e "$home/openrig.sqlite" ]; then
        mkdir -p "$home/backups/nix"
        ${node} ${backupScript} "$home/openrig.sqlite" "$home/backups/nix" "''${old:-unrecorded}" "$new"
      fi
      mkdir -p "$home"
      printf '%s\n' "$new" > "$record.tmp"
      mv "$record.tmp" "$record"
      echo "recorded OpenRig $new (was ''${old:-unrecorded})"
    '';
  };

  # Belt to the package's mode patch: the trees it copies into get the owner's
  # write bit back, so a copy made before the patch (or by a site a release
  # adds) can't block the next rewrite. Not the builtin policy references
  # (0444 by contract, unlinked before a rewrite), not the staged Codex
  # activity relay (it keeps the store's mode on purpose and is replaced by
  # rename), and not ~/.claude/skills or ~/.agents/skills (the skill
  # catalog's digests include the modes).
  modeBelt = pkgs.writeShellApplication {
    name = "openrig-mode-belt";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
    ];
    text = ''
      home="${home}"
      for dir in plugins runtime reference; do
        [ -d "$home/$dir" ] || continue
        find "$home/$dir" \( -path "$home/reference/policies/builtin/*" \
          -o -path "$home/runtime/assets/plugins/openrig-core/hooks/scripts/*" \) -prune \
          -o ! -type l ! -perm -u+w -print -exec chmod u+w {} +
      done
    '';
  };
in
{
  options.services.imperium.openrigGuest = {
    package = mkOption {
      type = types.package;
      default = self.packages.${system}.openrig;
      defaultText = lib.literalExpression "self.packages.\${system}.openrig";
      description = "The OpenRig package (modules/rites/_openrig/package.nix) the daemon and `rig` run from.";
    };
    allowDowngradeFrom = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "0.7.31";
      description = ''
        The version this guest last ran that `package` may replace although
        it is newer. Set it for one rollback, then drop it.
      '';
    };
    # Set by openrig.nix from the instance: who the rules and `fj` say the
    # agents are, and where the forge is.
    identity = {
      account = mkOption {
        type = types.strMatching "[A-Za-z0-9._-]+";
        example = "rig-personal";
        description = "The instance's forge account (`rig-<name>`).";
      };
      forgeHost = mkOption {
        type = types.str;
        example = "forge.ugalabugala.org";
        description = "The forge `fj` logs in to (`fj -H`); a URL with a scheme only for a test stub.";
      };
    };
    finalPackage = mkOption {
      type = types.package;
      readOnly = true;
      internal = true;
      description = "What the guest runs: `package`, or its copy with the rules (overlay.nix).";
    };
  }
  // import ./options.nix { inherit lib pkgs; };

  config = {
    assertions = [
      {
        assertion = !(cfg.settings ? "provider.selected") && !(cfg.settings ? "skills.router_line.enabled");
        message = "openrigGuest: set provider.selected and skills.router_line.enabled with `providers` and `routerLine`, not `settings`.";
      }
      {
        assertion = lib.length (lib.attrNames (lib.filterAttrs (_: h: h.default) cfg.humans)) <= 1;
        message = "openrigGuest: at most one of `humans` can be the default.";
      }
      {
        assertion = lib.all (id: builtins.match "[a-z0-9]([a-z0-9._-]*[a-z0-9])?" id != null) (
          lib.attrNames cfg.humans
        );
        message = "openrigGuest: a human's id is lowercase letters, digits, '.', '_' and '-' (OpenRig's ENTITY_ID_PATTERN).";
      }
      {
        assertion =
          cfg.mcpServers == null
          || lib.all (id: builtins.match "[A-Za-z0-9_-]+" id != null) (lib.attrNames cfg.mcpServers);
        message = "openrigGuest: an MCP server's id is letters, digits, '_' and '-' (a bare TOML key in Codex's fragment).";
      }
    ];

    services.imperium.openrigGuest.finalPackage = package;

    # Not in wheel: the agents run as this user with full permissions.
    users.users.rig = {
      isNormalUser = true;
      uid = 1000;
      linger = true;
      packages = [
        package
        pkgs.nodejs_22
        pkgs.tmux
        pkgs.git
        pkgs.openssh
        magos.herdr
        llm.claude-code
        llm.codex
        pkgs.ripgrep
        pkgs.fd
        pkgs.curl
        pkgs.file
        pkgs.unzip
        pkgs.htop
        # The OpenRig daemon checks with it that no other daemon holds its
        # database at startup ("ownership is unknown" without it).
        pkgs.lsof
        # node-gyp, should an npm module have no prebuilt binary.
        pkgs.python3
        pkgs.gnumake
        pkgs.gcc
      ]
      # The repositories' own check tools (README "OpenRig", seat tools).
      ++ cfg.seatTools
      ++ lib.optional cfg.devenv pkgs.devenv;
    };

    # A real file (mode), not a link into the store: Claude Code reads a
    # linked managed-settings.json too, but `claude doctor` then warns that
    # it leads outside /etc/claude-code.
    environment.etc."claude-code/managed-settings.json" = lib.mkIf (managedSettings != { }) {
      text = builtins.toJSON managedSettings + "\n";
      mode = "0444";
    };

    # A system unit as rig, so it can order after rig-secrets, and before
    # rig's user manager, so seats starting at boot have the login.
    systemd.services.rig-fj-login = lib.mkIf cfg.forgejo.cli {
      description = "Log fj in to the forge as the OpenRig instance's account";
      wantedBy = [ "multi-user.target" ];
      wants = [ "rig-secrets.service" ];
      after = [
        "rig-secrets.service"
        "local-fs.target"
      ];
      before = [ "user@${toString config.users.users.rig.uid}.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "rig";
        Group = "users";
        WorkingDirectory = "~";
        ExecStart = lib.getExe fjLogin;
      };
    };
    # npm-installed CLIs that ship their own binaries.
    programs.nix-ld.enable = true;
    environment.sessionVariables.OPENRIG_RIG_BIN = rigBin;
    environment.extraInit = ''
      export NPM_CONFIG_PREFIX="${npmPrefix}"
      # After the profile, so `rig` is the store package's.
      export PATH="$PATH:${npmPrefix}/bin"
      # Only rig can read it; everyone else skips it. Parsed, never
      # sourced: the value must not run as shell, whatever it holds.
      if [ -r ${claudeEnv} ]; then
        CLAUDE_CODE_OAUTH_TOKEN=$(sed -n 's/^CLAUDE_CODE_OAUTH_TOKEN=//p' ${claudeEnv})
        export CLAUDE_CODE_OAUTH_TOKEN
      fi
    '';

    # README "Run the daemon under a supervisor" in OpenRig's docs: the
    # entry in the foreground, KillMode=process so a daemon restart keeps
    # the tmux seats, and no restart on 69 (a held port). A refused downgrade
    # is retried until the start limit (RestartPreventExitStatus doesn't cover
    # ExecStartPre); the gate changes nothing when it refuses.
    systemd.user.services.openrig-daemon = {
      description = "OpenRig daemon";
      wantedBy = [ "default.target" ];
      environment = {
        NPM_CONFIG_PREFIX = "%h/.npm-global";
        OPENRIG_RIG_BIN = rigBin;
        PATH = lib.mkForce "/etc/profiles/per-user/%u/bin:/run/wrappers/bin:/run/current-system/sw/bin:%h/.npm-global/bin";
      };
      serviceConfig = {
        Type = "exec";
        # The agents it starts inherit the token ("-": start without it).
        EnvironmentFile = "-${claudeEnv}";
        # In order: the version gate first, so nothing touches a home a newer
        # OpenRig has run on.
        ExecStartPre = [
          (lib.getExe versionGate)
          (lib.getExe modeBelt)
          # Neither may keep the daemon down ("-"): openrig-reconcile fails
          # instead when the settings did not apply.
          "-${lib.getExe applyConfig}"
          "-${lib.getExe mergeGitExcludes}"
        ];
        ExecStart = "${node} ${package.daemonEntry}";
        Restart = "on-failure";
        RestartPreventExitStatus = 69;
        KillMode = "process";
      };
    };

    # Pulled in by every start of the daemon, so a restart reconciles too.
    systemd.user.services.openrig-reconcile = {
      description = "Apply the declared OpenRig people";
      wantedBy = [ "openrig-daemon.service" ];
      # Started by hand it fails on a stopped daemon instead of starting it.
      requisite = [ "openrig-daemon.service" ];
      after = [ "openrig-daemon.service" ];
      environment = {
        OPENRIG_RIG_BIN = rigBin;
        PATH = lib.mkForce "/etc/profiles/per-user/%u/bin:/run/wrappers/bin:/run/current-system/sw/bin";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe reconcile;
      };
    };

    # The secrets the agents' tools read, rewritten from the VM's credentials
    # at every boot (README "OpenRig"), on tmpfs, rig only. The Forgejo token
    # is the instance account's (tofunix mints it into the stygies var
    # openrig-<name>-forgejo-token). Missing or empty means no Forgejo login:
    # the file is empty and nothing fails. Anything but 40 hex digits leaves
    # it empty too, and fails the unit so it shows.
    systemd.services.rig-secrets = {
      description = "Install the OpenRig instance's secrets for rig";
      wantedBy = [ "multi-user.target" ];
      before = [ "user@${toString config.users.users.rig.uid}.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ImportCredential = "forgejo-token";
      };
      path = [
        pkgs.coreutils
        pkgs.gnugrep
      ];
      script = ''
        install -d -m 0700 -o rig -g users ${dirOf forgejoToken}
        token=""
        if [ -n "''${CREDENTIALS_DIRECTORY:-}" ] && [ -f "$CREDENTIALS_DIRECTORY/forgejo-token" ]; then
          token=$(tr -d '[:space:]' < "$CREDENTIALS_DIRECTORY/forgejo-token")
        fi
        status=0
        if [ -n "$token" ] && ! printf '%s' "$token" | grep -Eqx '[0-9a-f]{40}'; then
          echo "rig-secrets: the forgejo-token credential is not a Forgejo token (40 hex digits); no Forgejo login" >&2
          token=""
          status=1
        elif [ -z "$token" ]; then
          echo "rig-secrets: no Forgejo token; no Forgejo login"
        fi
        umask 077
        printf '%s' "$token" > ${forgejoToken}.tmp
        chown rig:users ${forgejoToken}.tmp
        mv ${forgejoToken}.tmp ${forgejoToken}
        exit "$status"
      '';
    };

    # Was OpenRig's block in ~/.tmux.conf (`rig setup`, not used here): mouse
    # on, and terminal.history_limit rows per pane. The other values are
    # tmux 3.8's own defaults, which programs.tmux would otherwise replace
    # (screen, a 500 ms escape time, a 12-hour clock). The daemon starts its
    # tmux server without -f, so it reads /etc/tmux.conf.
    programs.tmux = {
      enable = true;
      historyLimit =
        let
          rows = cfg.settings."terminal.history_limit" or 10000;
        in
        if lib.isInt rows then rows else lib.toInt rows;
      terminal = "tmux-256color";
      escapeTime = 10;
      clock24 = true;
      # The daemon (a user unit) never gets the TMUX_TMPDIR this would put in
      # shells, so `tmux attach`, `rig tui` and `rig terminal open` from a
      # login would look for a server the daemon never started.
      secureSocket = false;
      # No setgid wrapper for agents that run unconfined.
      withUtempter = false;
      extraConfig = "set -g mouse on";
    };
  };
}
