# The OpenRig part of a guest (README "OpenRig"): the rig user, its tools, the
# store package and the daemon's user unit. openrig.nix adds the microVM, the
# network and the credentials; checks.openrig-guest boots this part alone.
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

  inherit (cfg) package;
  node = lib.getExe package.nodejs;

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
  };

  config = {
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
        pkgs.jq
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
      ];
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
        ];
        ExecStart = "${node} ${package.daemonEntry}";
        Restart = "on-failure";
        RestartPreventExitStatus = 69;
        KillMode = "process";
      };
    };
  };
}
