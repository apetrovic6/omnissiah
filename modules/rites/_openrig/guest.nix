# The OpenRig part of a guest (docs/manual.md "OpenRig"): the rig user, its tools, the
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
  # The live `starter` rig still names agent specs in the npm install (docs/manual.md
  # "OpenRig", migration), so it stays on disk, behind the store package,
  # until `legacyNpmGlobal` is turned off.
  npmPrefix = "$HOME/.npm-global";
  # A stable name for the running package's tree: the declared teams name
  # their agents through it, so a package bump changes no spec.
  packageLink = "/etc/openrig/package";
  # The daemon's home; OpenRig reads OPENRIG_HOME only under a supervisor and
  # the unit doesn't set it.
  home = "$HOME/.openrig";
  # A stable name for the profile's `rig`, which seat hooks prefer over the
  # node + bin-wrapper.js path the daemon records.
  rigBin = "/etc/profiles/per-user/rig/bin/rig";

  # rig-secrets writes it (docs/manual.md "OpenRig", Forgejo token): the instance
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
    marker = if cfg.forgejo.rules then "## Forge: Forgejo, not GitHub" else null;
    inherit (cfg) mcpServers;
  };
  node = lib.getExe package.nodejs;
  rig = lib.getExe package;

  # docs/manual.md "OpenRig", rules. What every Claude Code process in the guest
  # reads as managed policy (2.1.334 reads /etc/claude-code on Linux; `claude
  # doctor` lists its rules as "managed policy settings"): the allowances
  # (the kernel's seats have no spec-level claude_permissions), the `gh`
  # deny, and the MCP servers OpenRig ships that the instance left out.
  # Absolute paths are `//…` in Claude Code's rules, and only Edit rules
  # cover file writes (doctor flags a Write rule).
  #
  # Each rule matches one command run bare (no `cd … &&`, `git -C`, `VAR=`),
  # and Claude Code checks every part of a chain or `$(…)` on its own. A
  # trailing `*` takes any arguments, so only commands whose every option is
  # harmless get one; the push and the multi-line PR text go through the
  # rig-pr-* helpers below. No git read rules: Claude Code runs git
  # status/diff/log/show by itself, and asks for their `--output=`. Fetch
  # only in exact forms: git takes unique option prefixes, so no deny
  # pattern keeps `--upload-pack` (a shell command) out of `git fetch *`.
  rigHome = config.users.users.rig.home;
  ref = cfg.forgejo.integrationRef;
  allow =
    lib.optionals cfg.allowances.rosters [ "Edit(/${rigHome}/.openrig/workspace/rosters/**)" ]
    ++ lib.optionals cfg.allowances.forgejoGit [
      "Bash(git switch *)"
      "Bash(git add *)"
      "Bash(git commit *)"
      "Bash(git fetch)"
      "Bash(git fetch origin)"
      "Bash(git fetch origin ${ref})"
      "Bash(rig-pr-open *)"
      "Bash(rig-pr-update *)"
      "Bash(rig-pr-edit *)"
      "Bash(fj whoami)"
      "Bash(fj pr view *)"
      "Bash(fj pr status *)"
      "Bash(fj pr search *)"
      "Bash(fj pr comment *)"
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

  # The pull request commands the rules teach (docs/manual.md "OpenRig", rules), so
  # a seat runs one allowed command instead of a push whose `$(base64 …)`
  # or quoted multi-line text Claude Code can't check (and asks about).
  # Each takes named options only and refuses anything else, pushes exactly
  # one refspec, HEAD:refs/for/<integrationRef>, to origin, and never
  # forces; the AGit options are built here.
  prArgs = ''
    usage() {
      echo "usage: $usage" >&2
      exit 2
    }
    need() {
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "$name: $1 needs a value" >&2
        usage
      fi
    }
    checkTopic() {
      if ! [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$ ]]; then
        echo "$name: topic '$1': letters, digits, '.', '_' and '-' only (at most 100)" >&2
        exit 2
      fi
    }
    checkFile() {
      if [ ! -f "$1" ] || [ ! -r "$1" ] || [ ! -s "$1" ]; then
        echo "$name: $1 is not a readable, non-empty file" >&2
        exit 2
      fi
      if [ "$(stat -c %s "$1")" -gt 65536 ]; then
        echo "$name: $1 is over 64 KiB" >&2
        exit 2
      fi
    }
    checkTitle() {
      if [ -z "$1" ] || [ "''${#1}" -gt 255 ] || [[ $1 == *$'\n'* || $1 == *$'\r'* ]]; then
        echo "$name: the title is one line, 1-255 characters" >&2
        exit 2
      fi
    }
    inCheckout() {
      git rev-parse --verify --quiet 'HEAD^{commit}' > /dev/null || {
        echo "$name: run it in the checkout, with a commit to push" >&2
        exit 2
      }
      git remote get-url origin > /dev/null || {
        echo "$name: the checkout has no remote named origin" >&2
        exit 2
      }
    }
    # The one push: no configured follow-tags or submodule pushes either.
    agitPush() {
      git -c push.followTags=false -c push.recurseSubmodules=no \
        push --no-follow-tags origin "HEAD:refs/for/${ref}" "$@"
    }
  '';
  prOpen = pkgs.writeShellApplication {
    name = "rig-pr-open";
    runtimeInputs = [
      pkgs.git
      pkgs.coreutils
    ];
    text = ''
      name=rig-pr-open
      usage="rig-pr-open --topic <topic> --title <title> --description-file <file>"
      ${prArgs}
      topic="" title="" desc=""
      while [ $# -gt 0 ]; do
        case $1 in
          --topic) need "$@"; topic=$2; shift 2 ;;
          --title) need "$@"; title=$2; shift 2 ;;
          --description-file) need "$@"; desc=$2; shift 2 ;;
          -h | --help) echo "usage: $usage"; exit 0 ;;
          *) echo "$name: unknown argument '$1'" >&2; usage ;;
        esac
      done
      if [ -z "$topic" ] || [ -z "$title" ] || [ -z "$desc" ]; then usage; fi
      checkTopic "$topic"
      checkTitle "$title"
      checkFile "$desc"
      inCheckout
      # Forgejo reads title and description only on the push that creates
      # the pull request; {base64} carries several lines.
      agitPush -o "topic=$topic" -o "title=$title" -o "description={base64}$(base64 -w0 < "$desc")"
    '';
  };
  prUpdate = pkgs.writeShellApplication {
    name = "rig-pr-update";
    runtimeInputs = [
      pkgs.git
      pkgs.coreutils
    ];
    text = ''
      name=rig-pr-update
      usage="rig-pr-update --topic <topic>"
      ${prArgs}
      topic=""
      while [ $# -gt 0 ]; do
        case $1 in
          --topic) need "$@"; topic=$2; shift 2 ;;
          -h | --help) echo "usage: $usage"; exit 0 ;;
          *) echo "$name: unknown argument '$1'" >&2; usage ;;
        esac
      done
      if [ -z "$topic" ]; then usage; fi
      checkTopic "$topic"
      inCheckout
      agitPush -o "topic=$topic"
    '';
  };
  prEdit = pkgs.writeShellApplication {
    name = "rig-pr-edit";
    runtimeInputs = [
      pkgs.forgejo-cli
      pkgs.coreutils
    ];
    text = ''
      name=rig-pr-edit
      usage="rig-pr-edit --pr <number> [--title <title>] [--description-file <file>]"
      ${prArgs}
      pr="" title="" desc=""
      while [ $# -gt 0 ]; do
        case $1 in
          --pr) need "$@"; pr=$2; shift 2 ;;
          --title) need "$@"; title=$2; shift 2 ;;
          --description-file) need "$@"; desc=$2; shift 2 ;;
          -h | --help) echo "usage: $usage"; exit 0 ;;
          *) echo "$name: unknown argument '$1'" >&2; usage ;;
        esac
      done
      if ! [[ $pr =~ ^[0-9]+$ ]]; then usage; fi
      if [ -z "$title" ] && [ -z "$desc" ]; then usage; fi
      if [ -n "$title" ]; then
        checkTitle "$title"
        fj pr edit "$pr" title "$title"
      fi
      if [ -n "$desc" ]; then
        checkFile "$desc"
        fj pr edit "$pr" body "$(cat "$desc")"
      fi
    '';
  };

  # Logs `fj` in as the instance's account (docs/manual.md "OpenRig", rules): the
  # login fj 0.7.0 keeps in ~/.local/share/forgejo-cli/keys.json, written
  # here with jq, with no network and no logout window (`fj auth add-token`
  # keeps an existing login, and would fetch the alias below from the forge
  # or silently skip it). The alias maps the SSH remotes' host:port
  # (ssh://forgejo@<host>:<port>/…) to the forge's web host; without it fj
  # sends a checkout's API calls to https://<host>:<port>/. The token is
  # read from its file by jq (--rawfile), never from the command line, and
  # never printed. Other hosts and aliases in the file are kept; the new
  # file replaces the old one in one rename. No token (none yet, or
  # rig-secrets refused it) leaves fj as it is.
  forgeHost = cfg.identity.forgeHost;
  sshAlias = lib.optionalString (
    cfg.identity.forgeSshPort != null
  ) "${forgeHost}:${toString cfg.identity.forgeSshPort}";
  fjLogin = pkgs.writeShellApplication {
    name = "rig-fj-login";
    runtimeInputs = [
      pkgs.jq
      pkgs.coreutils
    ];
    text = ''
      # orca.nix runs it as another user, with its own copy.
      tokenFile=''${RIG_FORGEJO_TOKEN_FILE:-${forgejoToken}}
      if [ ! -s "$tokenFile" ]; then
        echo "rig-fj-login: no Forgejo token in $tokenFile; fj left as it is"
        exit 0
      fi
      umask 077
      dir="''${XDG_DATA_HOME:-$HOME/.local/share}/forgejo-cli"
      keys=$dir/keys.json
      mkdir -p "$dir"
      old='{}'
      if [ -s "$keys" ] && jq -e 'type == "object"' "$keys" > /dev/null 2>&1; then
        old=$(cat "$keys")
      fi
      jq --rawfile token "$tokenFile" \
        --arg host ${lib.escapeShellArg forgeHost} --arg ssh ${lib.escapeShellArg sshAlias} '
        .hosts = ((.hosts // {}) + {($host): {type: "Application", token: ($token | rtrimstr("\n"))}})
        | .aliases = ((.aliases // {}) + (if $ssh == "" then {} else {($ssh): $host} end))
        | .default_ssh = (.default_ssh // [])
      ' <<< "$old" > "$keys.tmp"
      mv "$keys.tmp" "$keys"
      echo "rig-fj-login: fj logged in to ${forgeHost} as ${cfg.identity.account}${
        lib.optionalString (sshAlias != "") " (${sshAlias} -> ${forgeHost})"
      }"
    '';
  };

  # docs/manual.md "OpenRig", teams: each declared team rendered (team.nix), and
  # copied into OpenRig's spec library before every daemon start.
  teams = lib.mapAttrs (
    name: team:
    import ./team.nix { inherit lib pkgs; } {
      inherit
        name
        team
        package
        ;
      refRoot = packageLink;
    }
  ) cfg.teams;
  specsDir = "${home}/specs";

  # ExecStartPre: each team's folder, ~/.openrig/specs/<team>/, replaced by
  # the rendered one (a real copy: OpenRig refuses links in its home), but
  # only where the folder carries Nix's `.nix-owned` marker or doesn't
  # exist, so one made in the guest is never overwritten. A folder Nix made
  # for a team no longer declared is left (a stopped rig may still be
  # restored from it) and named in the journal.
  copyTeams = pkgs.writeShellApplication {
    name = "openrig-teams";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      specs="${specsDir}"
      mkdir -p "$specs"
      declared=" ${lib.concatStringsSep " " (lib.attrNames teams)} "
      put() {
        local name=$1 src=$2 dest="$specs/$1" tmp="$specs/.$1.nix-tmp"
        if [ -e "$dest" ] && [ ! -e "$dest/.nix-owned" ]; then
          echo "openrig-teams: $dest was made in the guest (no .nix-owned); team $name not written" >&2
          return
        fi
        rm -rf "$tmp"
        cp -r --no-preserve=mode,ownership "$src" "$tmp"
        printf '%s\n' "$src" > "$tmp/.nix-owned"
        rm -rf "$dest"
        mv "$tmp" "$dest"
      }
      ${lib.concatStrings (
        lib.mapAttrsToList (name: drv: "put ${lib.escapeShellArg name} ${drv}/spec\n") teams
      )}
      for marker in "$specs"/*/.nix-owned; do
        [ -e "$marker" ] || continue
        dir=$(dirname "$marker")
        if [[ $declared != *" $(basename "$dir") "* ]]; then
          echo "openrig-teams: $dir is no longer declared; left as it is (remove it once no rig uses it)"
        fi
      done
    '';
  };

  # ExecStartPre: the staging scripts the unpatched package left behind (it
  # called /bin/rm, overlay.nix), and any a seat never ran. Only OpenRig's
  # own names in that one folder, only an hour old or more (the daemon is
  # stopped here, and a pane runs its script as it starts).
  cleanStaging = pkgs.writeShellApplication {
    name = "openrig-clean-staging";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
    ];
    text = ''
      dir="${home}/run/tmux-staging"
      [ -d "$dir" ] || exit 0
      n=$(find "$dir" -maxdepth 1 -type f -name 'openrig-tmux-send-*.txt' -mmin +60 -print -delete | wc -l)
      if [ "$n" -gt 0 ]; then
        echo "openrig-clean-staging: removed $n stale staging script(s) from $dir"
      fi
    '';
  };

  # After each daemon start (openrig-reconcile), per declared team. The
  # live rig counts as the Nix team's only when every seat present in both
  # names the agent the Nix spec names; otherwise it is reported and left
  # alone (docs/manual.md "OpenRig", migration).
  reconcileTeams = lib.concatStrings (
    lib.mapAttrsToList (
      name: drv:
      "team ${
        lib.escapeShellArgs [
          name
          "${drv}/seats.json"
          (lib.boolToString cfg.teams.${name}.autoUp)
          "${drv}/spec"
        ]
      }\n"
    ) teams
  );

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

  # ExecStartPre (docs/manual.md "OpenRig", settings): `rig config set` for each key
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

  # After each daemon start (docs/manual.md "OpenRig", people): a declared person who
  # is missing is added; one who exists gets only display name and delivery
  # class set, so bindings, subscriptions and availability stay as made in
  # the guest. Never `human add --replace`, and nobody undeclared is touched.
  reconcile = pkgs.writeShellApplication {
    name = "openrig-reconcile";
    runtimeInputs = [
      package
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.jq
      pkgs.yq-go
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

      # Teams (docs/manual.md "OpenRig", teams). Errors are collected; drift is
      # only reported.
      errors=()
      tmp=$(mktemp -d)
      trap 'rm -rf "$tmp"' EXIT
      rigs=$(rig ps --json)
      rig_status() {
        jq -r --arg n "$1" 'first(.[] | select(.name == $n) | .status) // empty' <<< "$rigs"
      }
      team() {
        local name=$1 seats=$2 autoUp=$3 source=$4
        local dir="${specsDir}/$1" say="openrig-reconcile: team $1"
        local spec="$dir/rig.yaml" status
        if [ ! -e "$dir/.nix-owned" ] || [ ! -f "$spec" ]; then
          echo "$say: $dir isn't Nix's (see openrig-teams in the daemon's log); skipped" >&2
          errors+=("team $name: $dir isn't Nix's")
          return
        fi
        # The folder this build rendered, not one an earlier start left.
        if [ "$(cat "$dir/.nix-owned")" != "$source" ]; then
          echo "$say: $dir is from another build than this one (see openrig-teams in the daemon's log); skipped" >&2
          errors+=("team $name: $dir is stale")
          return
        fi
        status=$(rig_status "$name")
        if [ -z "$status" ]; then
          if [ "$autoUp" != true ]; then
            echo "$say: no rig of that name (autoUp is off; start it with: rig up $spec)"
            return
          fi
          echo "$say: no rig of that name; rig up $spec"
          if ! rig up "$spec" --timeout 600 < /dev/null; then
            errors+=("team $name: rig up $spec failed")
          fi
          rigs=$(rig ps --json)
          status=$(rig_status "$name")
          [ -n "$status" ] || return
        elif [ "$autoUp" = true ]; then
          # A rig that exists, stopped included, is never started here.
          echo "$say: the rig exists ($status); left as it is"
          if [ "$status" != running ] && rig ps --nodes --rig "$name" --full --json 2> /dev/null \
            | jq -e 'if type == "array" then . else .entries end | all(.intentionallyStopped != true)' > /dev/null; then
            # No seat was stopped on purpose: a `rig up` cut off half-way
            # (the daemon restarted), or seats that fell and couldn't come back.
            echo "$say: none of its seats was stopped on purpose; rig up $name --existing brings it back, or rig down $name --delete lets the next start make it anew"
          fi
        fi

        # Is it the Nix spec's rig? Every seat in both names the same agent.
        local nodes
        if ! nodes=$(rig ps --nodes --rig "$name" --full --json); then
          # Exit 3 still prints what it could read, as an envelope.
          if ! jq -e 'type == "object" and has("entries")' <<< "$nodes" > /dev/null 2>&1; then
            errors+=("team $name: rig ps --nodes failed")
            return
          fi
        fi
        jq 'if type == "array" then . else .entries end
          | map({key: (.canonicalSessionName // ((.logicalId | split(".") | join("-")) + "@" + .rigName)),
              value: {runtime, agentRef}}) | from_entries' \
          <<< "$nodes" > "$tmp/live.json"
        local foreign
        foreign=$(jq -r --slurpfile live "$tmp/live.json" '
          .[] | select($live[0][.seat] != null and $live[0][.seat].agentRef != .agentRef)
          | "\(.seat): \($live[0][.seat].agentRef) (Nix: \(.agentRef))"' "$seats")
        if [ -n "$foreign" ]; then
          echo "$say: DRIFT, the rig doesn't run the Nix spec's agents (docs/manual.md \"OpenRig\", migration); its seats are left alone:"
          printf '  %s\n' "$foreign"
          return
        fi

        # keep_alive relaunches a fallen seat from a snapshot, and the
        # periodic one comes only after 5 minutes: a running team without
        # one (just started) gets one now.
        if [ "$status" = running ] && [[ $(rig snapshot list "$name" 2>&1) == "No snapshots"* ]]; then
          echo "$say: no snapshot yet; taking one"
          if ! rig snapshot "$name" < /dev/null > /dev/null; then
            errors+=("team $name: rig snapshot failed")
          fi
        fi

        # Topology (pod and seat ids only), OpenRig's own comparison.
        local doctor
        doctor=$(rig doctor --spec "$spec" --json 2> /dev/null || true)
        if ! jq -er --arg say "$say" '
            first(.checks[] | select(.name == "spec_live_conformance"))
            | if .status == "pass" then "\($say): pods and seats: \(.message)"
              else "\($say): DRIFT (\(.status)): \(.message)" end' <<< "$doctor" 2> /dev/null; then
          errors+=("team $name: rig doctor --spec gave no conformance check")
        fi
        # Runtimes, seat by seat.
        jq -r --arg say "$say" --slurpfile live "$tmp/live.json" '
          .[] | select($live[0][.seat] != null and $live[0][.seat].runtime != .runtime)
          | "\($say): DRIFT: \(.seat) runs \($live[0][.seat].runtime), Nix says \(.runtime)"' "$seats"
        jq -r --slurpfile live "$tmp/live.json" '
          .[] | select($live[0][.seat] == null) | .seat' "$seats" | while read -r seat; do
          echo "$say: DRIFT: $seat is declared but not in the rig"
        done

        # What the rig records now (it warns about portability on stderr).
        if ! rig export "$name" -o "$tmp/export.yaml" > /dev/null 2>&1; then
          errors+=("team $name: rig export failed")
          return
        fi
        yq -o=json '.' "$tmp/export.yaml" > "$tmp/export.json"
        yq -o=json '.' "$spec" > "$tmp/spec.json"
        # The rest of each seat, as recorded against the Nix spec.
        jq -r --arg say "$say" --slurpfile live "$tmp/export.json" '
          def member($s; $p; $m): first($s.pods[]? | select(.id == $p) | .members[]? | select(.id == $m));
          def view: {cwd, model, keep_alive, profile, permission_policy,
                     startup: [.startup.files[]?.path]};
          (if (.permission_policy // null) != ($live[0].permission_policy // null) then
             "\($say): DRIFT: permission_policy is \($live[0].permission_policy // "unset"), Nix says \(.permission_policy // "unset")"
           else empty end),
          (. as $nix | .pods[] as $pod | $pod.members[] as $m
           | member($live[0]; $pod.id; $m.id) as $l | select($l != null)
           | ($m | view) as $want | ($l | view) as $got
           | $want | keys[] as $k | select($want[$k] != $got[$k])
           | "\($say): DRIFT: \($pod.id)-\($m.id)@\($nix.name) \($k) is \($got[$k] | tojson), Nix says \($want[$k] | tojson)")
        ' "$tmp/spec.json"

        # Claude Code tool rules: recorded per seat when the spec is first
        # applied, so a changed rule reaches an existing seat only this way
        # (its next launch; nothing restarts). A seat Nix gives no rules
        # keeps OpenRig's team default; rules recorded on it anyway can't be
        # taken back by a command, so that is only reported.
        local seat pod member want got
        while IFS=$'\t' read -r seat pod member; do
          [ "$(jq -r --arg s "$seat" '.[$s].runtime // ""' "$tmp/live.json")" = claude-code ] || continue
          norm='if . == null then null else {allow: (.allow // []), ask: (.ask // []), deny: (.deny // [])} end'
          want=$(jq -c --arg s "$seat" "first(.[] | select(.seat == \$s)) | .rules | $norm" "$seats")
          got=$(jq -c --arg p "$pod" --arg m "$member" \
            "first(.pods[]? | select(.id == \$p) | .members[]? | select(.id == \$m)) | .claude_permissions | $norm" \
            "$tmp/export.json")
          if [ "$want" = "$got" ]; then
            continue
          fi
          if [ "$want" = null ]; then
            echo "$say: DRIFT: $seat records Claude Code rules of its own, so it lacks OpenRig's team default; Nix declares none (rebuild the seat to drop them)"
            continue
          fi
          echo "$say: $seat: recording the declared Claude Code rules for its next launch"
          jq --arg s "$seat" 'first(.[] | select(.seat == $s)) | .rules' "$seats" > "$tmp/rules.json"
          if ! rig seat set-permissions "$seat" --rules "$tmp/rules.json" --reason nix --operator openrig-reconcile@nix < /dev/null; then
            errors+=("team $name: rig seat set-permissions $seat failed")
          fi
        done < <(jq -r '.[] | select(.runtime == "claude-code") | [.seat, .pod, .member] | @tsv' "$seats")
      }
      ${reconcileTeams}
      # Specs made in the guest that name an install path: they break when
      # it goes (the npm install), or with the next store package.
      for f in "${home}"/workspace/adapted/*/rig.yaml "${specsDir}"/*/rig.yaml; do
        [ -f "$f" ] || continue
        [ -e "$(dirname "$f")/.nix-owned" ] && continue
        if grep -qE 'npm-global|/nix/store/' "$f"; then
          echo "openrig-reconcile: WARNING: $f names an install path (npm-global or /nix/store): a rig made from it breaks when that path goes" >&2
        fi
      done
      if [ ''${#errors[@]} -gt 0 ]; then
        printf 'openrig-reconcile: %s\n' "''${errors[@]}" >&2
      fi

      # Fails, after the people and teams, when the daemon started without
      # some declared settings (openrig-apply-config), or a team step failed.
      if [ -e "${configFailed}" ]; then
        cat "${configFailed}" >&2
        exit 1
      fi
      if [ ''${#errors[@]} -gt 0 ]; then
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

  # docs/manual.md "OpenRig", upgrades. Migrations only go forward, so an older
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
      (docs/manual.md "OpenRig", rollback): set allowDowngradeFrom = "$old" for this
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
  imports = [
    (import ./orca.nix {
      inherit (llm) orca omp;
      inherit (magos) agy;
      inherit claudeEnv forgejoToken fjLogin;
      # Without the part about OpenRig's seats.
      rules = lib.head (
        lib.splitString "\n## Seats" (
          import ./rules.nix { inherit lib; } {
            host = cfg.identity.forgeHost;
            inherit (cfg.identity) account;
            inherit (cfg.forgejo) integrationRef;
            fjLogin = cfg.forgejo.cli;
          }
        )
      );
      tools = [
        llm.claude-code
        llm.codex
        pkgs.git
        pkgs.openssh
        pkgs.nodejs_22
        pkgs.ripgrep
        pkgs.fd
        pkgs.curl
        prOpen
        prUpdate
        prEdit
      ]
      ++ cfg.seatTools
      ++ lib.optional cfg.devenv pkgs.devenv;
    })
  ];

  options.services.imperium.openrigGuest = {
    # Set by openrig.nix from the instance's `orca`.
    orca = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Orca's server next to OpenRig, as the user `orca` (orca.nix).";
      };
      port = mkOption {
        type = types.port;
        default = 6768;
        description = "The port it listens on.";
      };
      pairingAddress = mkOption {
        type = types.str;
        default = "127.0.0.1";
        description = "The address pairing links name.";
      };
    }
    // import ./orca-options.nix { inherit lib; };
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
        type = types.strMatching "[A-Za-z0-9.-]+";
        example = "forge.ugalabugala.org";
        description = "The forge's web host, which `fj` logs in to (https).";
      };
      forgeSshPort = mkOption {
        type = types.nullOr types.port;
        default = null;
        example = 2222;
        description = "The port of the forge's SSH remotes (ssh://…@<forgeHost>:<port>/…), aliased to forgeHost for `fj`.";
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
      {
        assertion = lib.all (t: builtins.match "[a-z][a-z0-9-]*" t != null) (lib.attrNames cfg.teams);
        message = "openrigGuest: a team's name is a lowercase letter, then lowercase letters, digits and '-'.";
      }
      {
        assertion = !(cfg.teams ? kernel);
        message = "openrigGuest: `kernel` is OpenRig's own rig; it can't be a declared team.";
      }
    ];
    # A Codex seat needs the instance's Codex login, made by hand once
    # (`codex login --device-auth` as rig in the guest).
    warnings = lib.concatLists (
      lib.mapAttrsToList (
        name: team:
        lib.optional
          (
            team.runtime == "codex"
            || lib.any (pod: lib.any (s: s.runtime == "codex") (lib.attrValues pod)) (lib.attrValues team.seats)
          )
          "openrigGuest: team ${name} has Codex seats; they need `codex login --device-auth` as rig in the guest (docs/manual.md \"OpenRig\", teams)."
      ) cfg.teams
    );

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
      # The repositories' own check tools (docs/manual.md "OpenRig", seat tools).
      ++ cfg.seatTools
      # The pull request commands the rules teach.
      ++ [
        prOpen
        prUpdate
        prEdit
      ]
      ++ lib.optional cfg.devenv pkgs.devenv;
    };

    # A real file (mode), not a link into the store: Claude Code reads a
    # linked managed-settings.json too, but `claude doctor` then warns that
    # it leads outside /etc/claude-code.
    # The running package's tree, for the declared teams' agent refs. A
    # link outside OpenRig's home (it refuses links inside it).
    environment.etc."openrig/package".source = package.cliRoot;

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
        # Local file work only; never hold rig's user manager for long.
        TimeoutStartSec = 30;
      };
    };
    # npm-installed CLIs that ship their own binaries.
    programs.nix-ld.enable = true;
    environment.sessionVariables.OPENRIG_RIG_BIN = rigBin;
    environment.extraInit =
      lib.optionalString cfg.legacyNpmGlobal ''
        export NPM_CONFIG_PREFIX="${npmPrefix}"
        # After the profile, so `rig` is the store package's.
        export PATH="$PATH:${npmPrefix}/bin"
      ''
      + ''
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
        OPENRIG_RIG_BIN = rigBin;
        PATH = lib.mkForce (
          "/etc/profiles/per-user/%u/bin:/run/wrappers/bin:/run/current-system/sw/bin"
          + lib.optionalString cfg.legacyNpmGlobal ":%h/.npm-global/bin"
        );
      }
      // lib.optionalAttrs cfg.legacyNpmGlobal { NPM_CONFIG_PREFIX = "%h/.npm-global"; };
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
          # The declared teams' folders (openrig-reconcile reports a team
          # whose folder isn't Nix's), and old staging scripts.
          "-${lib.getExe copyTeams}"
          "-${lib.getExe cleanStaging}"
        ];
        ExecStart = "${node} ${package.daemonEntry}";
        Restart = "on-failure";
        RestartPreventExitStatus = 69;
        KillMode = "process";
      };
    };

    # Pulled in by every start of the daemon, so a restart reconciles too.
    systemd.user.services.openrig-reconcile = {
      description = "Apply the declared OpenRig people and teams";
      wantedBy = [ "openrig-daemon.service" ];
      # Started by hand it fails on a stopped daemon instead of starting it.
      requisite = [ "openrig-daemon.service" ];
      after = [ "openrig-daemon.service" ];
      # A daemon restart stops a run in progress and starts a fresh one, so
      # the new daemon is always reconciled.
      partOf = [ "openrig-daemon.service" ];
      environment = {
        OPENRIG_RIG_BIN = rigBin;
        PATH = lib.mkForce "/etc/profiles/per-user/%u/bin:/run/wrappers/bin:/run/current-system/sw/bin";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe reconcile;
        # The daemon wait (3 min), 11 min per autoUp team (`rig up` waits
        # 10), 2 per team (doctor, export).
        TimeoutStartSec = "${
          toString (
            5
            + 11 * lib.length (lib.filter (t: t.autoUp) (lib.attrValues cfg.teams))
            + 2 * lib.length (lib.attrNames cfg.teams)
          )
        }min";
      };
    };

    # The secrets the agents' tools read, rewritten from the VM's credentials
    # at every boot (docs/manual.md "OpenRig"), on tmpfs, rig only. The Forgejo token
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
