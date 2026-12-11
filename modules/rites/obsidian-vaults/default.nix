# Obsidian vaults as plain folders for the agents (HOM-53; docs/manual.md "Obsidian
# sync"): one livesync-cli daemon per agent vault keeps
# /srv/obsidian/vaults/<vault> in sync with the vault's CouchDB database, and a
# git history of the folder is kept beside it. Imported by stygies.
#
# Per vault `<v>` with `vaults.<v>.enable`:
#   livesync-<v>               User and service. Its ExecStart, in order:
#                              1. writes the CLI's settings from the vault's
#                                 clan vars, through a one-time Setup URI made
#                                 the way the plugin's generator makes one
#                                 (livesync-cli-setup-uri), when the vars, the
#                                 URL or the CLI's version changed. It replaces
#                                 only the remote, credential and E2EE fields,
#                                 so what `fetch` recorded stays, and it waits
#                                 while a fetch is unfinished;
#                              2. refuses to go on until a device has
#                                 initialised the remote (its milestone
#                                 document exists): a fetch, even by a plain
#                                 vault member, would otherwise initialise it
#                                 from this empty folder;
#                              3. fetches once (`fetch --force`) and records the
#                                 milestone's `created`. An interrupted fetch is
#                                 retried by the next start, as upstream says;
#                                 never delete reconstruction.json;
#                              4. execs `daemon --interval`.
#                              A failure is an ordinary restart a minute later,
#                              without limit; a deploy never waits for it.
#                              Only the START is guarded: a running daemon that
#                              finds its database emptied (a lost CouchDB
#                              volume, the Job recreating the database)
#                              initialises it from its own copy within one
#                              poll. The watchdog reports that, it can't stop it.
#   obsidian-<v>               Group of the folder and the history. Agents that
#                              get the vault are added with `members` (HOM-53
#                              PR 3), nobody else.
#   obsidian-perms-<v>         Before each history run and each daemon start:
#                              gives the group back read/write on what an
#                              agent copied, moved or saved in with a narrower
#                              mode or another group, so the daemon can read
#                              and overwrite it. When it repaired something it
#                              restarts the daemon, whose start scan picks up
#                              what it couldn't read (an agent's 0700 directory
#                              even makes it exit).
#   obsidian-history-<v>       Every 5 minutes, commits the folder into
#                              /srv/obsidian/history/<v>.git when it changed.
#                              Files over 20 MB stay out, as they do from sync.
#   livesync-watchdog-<v>      Every 15 minutes, fails (and says why in the
#                              journal) when the daemon is not running, its
#                              last replication error has not been followed by
#                              a recovery, a fetch is unfinished, the remote
#                              refuses the vault login (a device's rebuild
#                              resets _security: sync the obsidian app), the
#                              remote's milestone is gone or newer than the
#                              one fetched (a device rebuilt it, or the daemon
#                              re-initialised an emptied database), or the
#                              nodes' compatibility values differ. The daemon
#                              never exits on replication errors, so this is
#                              the stall alarm (PrometheusRule `obsidian`). It
#                              never runs livesync-cli (one process per
#                              database) and never repairs anything.
#   livesync-restart-<v>       Daily try-restart.
#   livesync-refetch <v>       (root) Throw the local database away and fetch
#                              again, after a device rebuilt the remote.
#
# Layout:
#   /srv/obsidian              root 0711: no listing.
#   vaults/<v>                 livesync-<v>:obsidian-<v> 2770, with a default
#                              ACL giving the group rw, so the daemon and the
#                              agents can change each other's files whatever
#                              their umask.
#   history/<v>.git            livesync-<v>:obsidian-<v> 2750: the group reads,
#                              only the daemon's user writes.
#   /var/lib/livesync/<v>      0700: the CLI's PouchDB and settings.json (the
#                              CLI keeps the login, passphrase and ID key in it
#                              obfuscated, not encrypted: it is a secret).
#
# The daemon has CAP_FOWNER, limited to the paths it can write: the CLI writes a
# pulled file in place and then sets its mtime, which on a file an agent
# created needs the owner's rights. obsidian-perms has CAP_FOWNER and
# CAP_CHOWN (to give a moved-in file the vault's group).
{ self, config, ... }:
let
  inherit (config.noosphere) domain;
  obsidian = self.lib.obsidian;
  agentVaults = builtins.filter (name: obsidian.vaults.${name}.agent != null) (
    builtins.attrNames obsidian.vaults
  );
  # The LiveSync size limit (docs/manual.md "Maximum file size"), also kept out of git.
  maxSizeMB = 20;
in
{
  perSystem =
    { pkgs, ... }:
    {
      packages.livesync-cli = pkgs.callPackage ./_livesync-cli.nix { };
    };

  flake.nixosModules.obsidian-vaults =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (lib)
        mkEnableOption
        mkIf
        mkOption
        types
        ;
      cfg = config.services.imperium.obsidianVaults;
      enabled = lib.filterAttrs (_: vault: vault.enable) cfg.vaults;
      root = "/srv/obsidian";
      vaultDir = name: "${root}/vaults/${name}";
      historyDir = name: "${root}/history/${name}.git";
      stateDir = name: "/var/lib/livesync/${name}";
      user = name: "livesync-${name}";
      group = name: "obsidian-${name}";
      database = name: "vault-${name}";
      # Bump to rewrite every daemon's settings on the next start.
      settingsRevision = "1";

      # The vault login as a curl config on stdin, so it never reaches argv.
      curlLogin =
        name: ''printf 'user = "%s:%s"\n' ${user name} "$(cat "$CREDENTIALS_DIRECTORY/password")"'';
      milestoneUrl = name: "${cfg.couchdbUrl}/${database name}/_local/obsydian_livesync_milestone";

      # The settings fields `setup` derives from the vars; everything else in
      # an existing settings.json (the local database's suffix and path
      # normalisation that `fetch` recorded, ...) is kept.
      managedSettings = [
        "couchDB_URI"
        "couchDB_USER"
        "couchDB_PASSWORD"
        "couchDB_DBNAME"
        "encryptedCouchDBConnection"
        "remoteConfigurations"
        "activeConfigurationId"
        "remoteType"
        "encrypt"
        "passphrase"
        "encryptedPassphrase"
        "usePathObfuscation"
        "idDerivationVersion"
        "idDerivationKey"
        "encryptedIdDerivationKey"
        "configPassphraseStore"
        "syncMaxSizeInMB"
        "isConfigured"
      ];

      prepare =
        name:
        pkgs.writeShellApplication {
          name = "livesync-${name}-prepare";
          runtimeInputs = [
            cfg.package
            pkgs.coreutils
            pkgs.jq
          ];
          text = ''
            umask 077
            state=${stateDir name}
            settings=$state/settings.json
            creds=$CREDENTIALS_DIRECTORY
            if [ -e "$state/.livesync/reconstruction.json" ]; then
              echo "a fetch is unfinished: keeping the settings it started with"
              exit 0
            fi
            inputs=$(cat "$creds/password" "$creds/passphrase" "$creds/id-key" \
              <(printf '%s\n' ${
                lib.escapeShellArgs [
                  cfg.couchdbUrl
                  (user name)
                  (database name)
                  cfg.package.version
                  settingsRevision
                ]
              }) | sha256sum | cut -d' ' -f1)
            if [ -f "$settings" ] && [ "$(cat "$state/settings.inputs" 2>/dev/null)" = "$inputs" ]; then
              exit 0
            fi

            generated=$(
              LIVESYNC_HOST=${lib.escapeShellArg cfg.couchdbUrl} \
              LIVESYNC_USER=${user name} \
              LIVESYNC_DB=${database name} \
              LIVESYNC_PASS_FILE=$creds/password \
              LIVESYNC_PASSPHRASE_FILE=$creds/passphrase \
              LIVESYNC_ID_KEY_FILE=$creds/id-key \
                livesync-cli-setup-uri
            )
            { read -r passphrase; read -r uri; } <<< "$generated"
            # Into a scratch database and file: `setup` must not touch the real
            # local database, and the real settings change in one rename.
            scratch=$state/setup-scratch
            rm -rf "$scratch"
            mkdir "$scratch"
            printf '%s\n' "$passphrase" \
              | livesync-cli "$scratch" --settings "$scratch/settings.json" setup "$uri" > /dev/null
            if [ -f "$settings" ]; then
              jq -s --argjson keys ${lib.escapeShellArg (builtins.toJSON managedSettings)} \
                '.[0] + (.[1] | with_entries(select(.key as $k | $keys | index($k))))' \
                "$settings" "$scratch/settings.json" > "$state/settings.json.new"
            else
              cp "$scratch/settings.json" "$state/settings.json.new"
            fi
            mv "$state/settings.json.new" "$settings"
            rm -rf "$scratch"
            printf '%s' "$inputs" > "$state/settings.inputs"
            echo "settings written"
          '';
        };

      # Exit 0 only when the remote has been initialised by a device.
      guard =
        name:
        pkgs.writeShellApplication {
          name = "livesync-${name}-guard";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.curl
          ];
          text = ''
            code=$(${curlLogin name} | curl -sS -o /dev/null -w '%{http_code}' -K - \
              ${lib.escapeShellArg (milestoneUrl name)}) || true
            case "$code" in
              200) exit 0 ;;
              404) echo "remote not initialised: set up the vault's first device (docs/manual.md); the daemon never creates the vault" >&2 ;;
              401 | 403) echo "access denied (HTTP $code): sync the obsidian app so its Job re-applies the vault's _security" >&2 ;;
              *) echo "CouchDB unreachable (HTTP $code)" >&2 ;;
            esac
            exit 1
          '';
        };

      fetchOnce =
        name:
        pkgs.writeShellApplication {
          name = "livesync-${name}-fetch";
          runtimeInputs = [
            cfg.package
            pkgs.coreutils
            pkgs.curl
            pkgs.jq
          ];
          text = ''
            state=${stateDir name}
            [ -e "$state/fetched" ] && exit 0
            echo "fetching ${name} from the remote"
            livesync-cli "$state" --settings "$state/settings.json" --vault ${vaultDir name} ${lib.escapeShellArgs cfg.extraArgs} \
              fetch --force --write-settings
            # The remote this copy belongs to: the watchdog compares it.
            ${curlLogin name} | curl -sSf -K - ${lib.escapeShellArg (milestoneUrl name)} \
              | jq -er .created > "$state/milestone-created"
            touch "$state/fetched"
          '';
        };

      run =
        name:
        pkgs.writeShellApplication {
          name = "livesync-${name}-run";
          runtimeInputs = [
            (prepare name)
            (guard name)
            (fetchOnce name)
          ];
          text = ''
            livesync-${name}-prepare
            livesync-${name}-guard
            livesync-${name}-fetch
            exec ${
              lib.escapeShellArgs (
                [
                  (lib.getExe cfg.package)
                  (stateDir name)
                  "--settings"
                  "${stateDir name}/settings.json"
                  "--vault"
                  (vaultDir name)
                ]
                ++ cfg.extraArgs
                ++ [
                  "--interval"
                  (toString cfg.interval)
                  "daemon"
                ]
              )
            }
          '';
        };

      # Files an agent copied (cp keeps 0644), saved atomically (mkstemp: 0600),
      # installed with a mode, or moved in from its home (its own group, no
      # ACL) are not group-writable, and some not even readable: the daemon
      # couldn't push them or write a device's edit into them, and git couldn't
      # commit them. Directories need rwx and the setgid bit.
      perms =
        name:
        pkgs.writeShellApplication {
          name = "obsidian-perms-${name}";
          runtimeInputs = [
            pkgs.acl
            pkgs.coreutils
            pkgs.findutils
          ];
          text = ''
            g=${group name}
            # Directories one by one before find descends into them, so an
            # agent's 0700 directory is opened first.
            fixed=$(
              find ${vaultDir name} -type d \( ! -group "$g" -o ! -perm -g=rwx -o ! -perm -g+s \) \
                -print -exec chgrp "$g" {} \; -exec chmod g+rwxs {} \; \
                -exec setfacl -m "default:group:$g:rwX,default:mask::rwX,default:other::---" {} \;
              find ${vaultDir name} -type f \( ! -group "$g" -o ! -perm -g=rw \) \
                -print -exec chgrp "$g" {} + -exec chmod g+rw {} +
            )
            if [ -n "$fixed" ]; then
              printf 'repaired: %s\n' "$fixed"
              # The daemon may have skipped these while it couldn't read them
              # (or exited: its watcher can't open a 0700 directory). The
              # restart after this run rescans the folder.
              touch "$RUNTIME_DIRECTORY/changed"
            fi
          '';
        };

      history =
        name:
        pkgs.writeShellApplication {
          name = "obsidian-history-${name}";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.findutils
            pkgs.git
            pkgs.gnused
          ];
          text = ''
            export GIT_DIR=${historyDir name} GIT_WORK_TREE=${vaultDir name}
            [ -f "$GIT_DIR/HEAD" ] || git init -q -b main
            # Like sync, the history skips files over ${toString maxSizeMB} MB.
            large=$(find "$GIT_WORK_TREE" -type f -size +${toString (maxSizeMB * 1024)}k -printf '%P\n')
            mkdir -p "$GIT_DIR/info"
            printf '%s\n' "$large" | sed -e '/^$/d' -e 's/[][*?\\]/\\&/g' -e 's|^|/|' > "$GIT_DIR/info/exclude"
            if [ -n "$large" ]; then
              printf '%s\n' "$large" | while IFS= read -r path; do
                git rm -q --cached --ignore-unmatch -- "$path"
              done
            fi
            # A file that still can't be read (obsidian-perms runs first) is
            # skipped and named in the journal, not a reason to commit nothing.
            git add -A --ignore-errors || echo "some files could not be added" >&2
            if ! git diff --cached --quiet; then
              git -c user.name=${user name} -c user.email=${user name}@${config.networking.hostName} \
                commit -q -m "${name} $(date -u +%FT%TZ)"
            fi
            git gc --auto --quiet
          '';
        };

      watchdog =
        name:
        pkgs.writeShellApplication {
          name = "livesync-watchdog-${name}";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.curl
            pkgs.gnugrep
            pkgs.jq
            pkgs.systemd
          ];
          text = ''
            unit=livesync-${name}.service
            state=${stateDir name}
            problems=()
            active=$(systemctl is-active "$unit") || true
            [ "$active" = active ] || problems+=("$unit is $active")
            if [ -e "$state/.livesync/reconstruction.json" ]; then
              problems+=("a fetch is unfinished (reconstruction.json); the daemon retries it at its next start")
            fi
            # This run's lines only, and only if the last error was not
            # followed by a recovery.
            invocation=$(systemctl show -p InvocationID --value "$unit")
            last=$(journalctl -u "$unit" ''${invocation:+"_SYSTEMD_INVOCATION_ID=$invocation"} --since -15min -o cat \
              | grep -E 'Poll error|consecutive failures|Initial replication failed|Replication recovered|remote not initialised|access denied|unreachable' \
              | tail -n 1) || true
            if [ -n "$last" ] && [[ "$last" != *"Replication recovered"* ]]; then
              problems+=("replication is failing: $last")
            fi

            login() { ${curlLogin name}; }
            code=$(login | curl -sS -o /dev/null -w '%{http_code}' -K - \
              ${lib.escapeShellArg "${cfg.couchdbUrl}/${database name}"}) || true
            case "$code" in
              200)
                milestone=$(login | curl -sS -K - ${lib.escapeShellArg (milestoneUrl name)}) || true
                created=$(jq -r '.created // empty' <<< "$milestone" 2>/dev/null) || true
                fetched=$(cat "$state/milestone-created" 2>/dev/null) || true
                if [ -z "$created" ]; then
                  problems+=("the remote has no milestone: its database was emptied")
                elif [ -n "$fetched" ] && [ "$created" != "$fetched" ]; then
                  problems+=("the remote was re-initialised after this copy was fetched: by a device's rebuild (then: livesync-refetch ${name}), or by this daemon after the database was emptied (docs/manual.md)")
                fi
                if ! jq -e '[.tweak_values[]? | del(.tweakModified, .syncMaxSizeInMB)] | unique | length <= 1' <<< "$milestone" > /dev/null 2>&1; then
                  problems+=("the nodes' compatibility values differ: $(jq -c '.tweak_values | keys' <<< "$milestone")")
                fi
                ;;
              401 | 403) problems+=("the vault login is refused (HTTP $code): sync the obsidian app") ;;
              *) problems+=("CouchDB answered HTTP $code") ;;
            esac
            if [ "''${#problems[@]}" -gt 0 ]; then
              printf '${name}: %s\n' "''${problems[@]}" >&2
              exit 1
            fi
            echo "${name}: ok"
          '';
        };

      refetch = pkgs.writeShellApplication {
        name = "livesync-refetch";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.systemd
        ];
        text = ''
          case "''${1:-}" in
            ${lib.concatStringsSep " | " (builtins.attrNames enabled)}) ;;
            *) echo "usage: livesync-refetch <${lib.concatStringsSep "|" (builtins.attrNames enabled)}>" >&2; exit 2 ;;
          esac
          systemctl stop "livesync-$1.service"
          rm -f "/var/lib/livesync/$1/fetched" "/var/lib/livesync/$1/milestone-created"
          systemctl start "livesync-$1.service"
          echo "livesync-$1 refetches now; follow it with: journalctl -fu livesync-$1"
        '';
      };

      credentials = name: vault: [
        "password:${vault.passwordFile}"
        "passphrase:${vault.passphraseFile}"
        "id-key:${vault.idKeyFile}"
      ];

      hardening = name: {
        User = user name;
        Group = group name;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
      };
    in
    {
      options.services.imperium.obsidianVaults = {
        package = mkOption {
          type = types.package;
          default = pkgs.callPackage ./_livesync-cli.nix { };
          defaultText = lib.literalExpression "livesync-cli";
          description = "livesync-cli, at the release matching the plugin on the devices.";
        };
        couchdbUrl = mkOption {
          type = types.str;
          default = "https://${obsidian.host}.${domain}";
          description = "The CouchDB the vaults sync with (the cluster's, through the LAN Traefik).";
        };
        interval = mkOption {
          type = types.ints.positive;
          default = 30;
          description = "Seconds between the daemon's polls (`daemon --interval`; no long-lived _changes requests).";
        };
        extraArgs = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "--verbose" ];
          description = "Extra livesync-cli options for the daemon and its fetch.";
        };
        vaults = lib.genAttrs agentVaults (
          name:
          mkOption {
            default = { };
            description = "The `${name}` vault (cartographa/_obsidian.nix).";
            type = types.submodule {
              options = {
                enable = mkEnableOption "the ${name} vault's folder, sync daemon and history. Only once a device has initialised its remote";
                members = mkOption {
                  type = types.listOf types.str;
                  default = [ ];
                  description = "Users that get the folder (read/write) and its history (read).";
                };
                passwordFile = mkOption {
                  type = types.path;
                  default = config.clan.core.vars.generators."obsidian-vault-${name}".files.password.path;
                  defaultText = lib.literalExpression ''config.clan.core.vars.generators."obsidian-vault-${name}".files.password.path'';
                  description = "The vault's CouchDB password.";
                };
                passphraseFile = mkOption {
                  type = types.path;
                  default = config.clan.core.vars.generators."obsidian-vault-${name}-e2ee".files.passphrase.path;
                  defaultText = lib.literalExpression ''config.clan.core.vars.generators."obsidian-vault-${name}-e2ee".files.passphrase.path'';
                  description = "The vault's E2EE passphrase.";
                };
                idKeyFile = mkOption {
                  type = types.path;
                  default = config.clan.core.vars.generators."obsidian-vault-${name}-e2ee".files.id-key.path;
                  defaultText = lib.literalExpression ''config.clan.core.vars.generators."obsidian-vault-${name}-e2ee".files.id-key.path'';
                  description = "The vault's ID recovery code (`sls-id-v1:` and 64 hex digits).";
                };
              };
            };
          }
        );
      };

      config = mkIf (enabled != { }) {
        users.users = lib.mapAttrs' (
          name: _:
          lib.nameValuePair (user name) {
            isSystemUser = true;
            group = group name;
            home = stateDir name;
          }
        ) enabled;
        users.groups = lib.mapAttrs' (
          name: vault: lib.nameValuePair (group name) { inherit (vault) members; }
        ) enabled;

        systemd.tmpfiles.rules = [
          "d ${root} 0711 root root -"
          "d ${root}/vaults 0711 root root -"
          "d ${root}/history 0711 root root -"
        ]
        ++ lib.concatLists (
          lib.mapAttrsToList (name: _: [
            "d ${vaultDir name} 2770 ${user name} ${group name} -"
            "A+ ${vaultDir name} - - - - default:group:${group name}:rwX,default:mask::rwX,default:other::---,group:${group name}:rwX,mask::rwX"
            "d ${historyDir name} 2750 ${user name} ${group name} -"
          ]) enabled
        );

        # Members read the history with git as themselves.
        programs.git = {
          enable = true;
          config.safe.directory = map historyDir (builtins.attrNames enabled);
        };

        environment.systemPackages = [
          cfg.package
          refetch
        ];

        systemd.services = lib.mkMerge (
          lib.mapAttrsToList (name: vault: {
            "livesync-${name}" = {
              description = "Obsidian vault ${name}: livesync-cli daemon";
              wantedBy = [ "multi-user.target" ];
              # Every start, the automatic restarts too, repairs the folder
              # first: an agent's 0700 directory makes the daemon exit.
              wants = [
                "network-online.target"
                "obsidian-perms-${name}.service"
              ];
              after = [
                "network-online.target"
                "systemd-tmpfiles-setup.service"
                "obsidian-perms-${name}.service"
              ];
              unitConfig.StartLimitIntervalSec = 0;
              environment.HOME = stateDir name;
              serviceConfig = hardening name // {
                Type = "exec";
                LoadCredential = credentials name vault;
                StateDirectory = "livesync/${name}";
                StateDirectoryMode = "0700";
                ReadWritePaths = [ (vaultDir name) ];
                UMask = "0007";
                AmbientCapabilities = [ "CAP_FOWNER" ];
                CapabilityBoundingSet = [ "CAP_FOWNER" ];
                ExecStart = lib.getExe (run name);
                Restart = "on-failure";
                RestartSec = 60;
                MemoryMax = "2G";
              };
            };

            "obsidian-perms-${name}" = {
              description = "Obsidian vault ${name}: give the group back what an agent's files lack";
              after = [ "systemd-tmpfiles-setup.service" ];
              serviceConfig = hardening name // {
                Type = "oneshot";
                ExecStart = lib.getExe (perms name);
                # As root, but only this: restart the daemon when files were
                # repaired. The repair itself runs as the vault user, in a
                # sandbox where only the vault is writable, so a file an agent
                # swaps for a symlink can't redirect it.
                ExecStartPost = "+${pkgs.writeShellScript "obsidian-perms-${name}-restart" ''
                  if [ -e /run/obsidian-perms-${name}/changed ]; then
                    ${lib.getExe' pkgs.systemd "systemctl"} try-restart --no-block livesync-${name}.service
                  fi
                ''}";
                RuntimeDirectory = "obsidian-perms-${name}";
                ReadWritePaths = [ (vaultDir name) ];
                AmbientCapabilities = [
                  "CAP_FOWNER"
                  "CAP_CHOWN"
                ];
                CapabilityBoundingSet = [
                  "CAP_FOWNER"
                  "CAP_CHOWN"
                ];
                # It sets the directories' setgid bit.
                RestrictSUIDSGID = false;
                PrivateNetwork = true;
              };
            };

            "obsidian-history-${name}" = {
              description = "Obsidian vault ${name}: commit the folder to its history";
              requires = [ "obsidian-perms-${name}.service" ];
              after = [
                "systemd-tmpfiles-setup.service"
                "obsidian-perms-${name}.service"
              ];
              serviceConfig = hardening name // {
                Type = "oneshot";
                ExecStart = lib.getExe (history name);
                ReadOnlyPaths = [ (vaultDir name) ];
                ReadWritePaths = [ (historyDir name) ];
                UMask = "0027";
                CapabilityBoundingSet = "";
                PrivateNetwork = true;
              };
            };

            "livesync-watchdog-${name}" = {
              description = "Obsidian vault ${name}: is the sync daemon working";
              serviceConfig = hardening name // {
                Type = "oneshot";
                ExecStart = lib.getExe (watchdog name);
                LoadCredential = [ "password:${vault.passwordFile}" ];
                SupplementaryGroups = [ "systemd-journal" ];
                CapabilityBoundingSet = "";
              };
            };

            "livesync-restart-${name}" = {
              description = "Obsidian vault ${name}: daily restart of the sync daemon";
              serviceConfig = {
                Type = "oneshot";
                ExecStart = "${lib.getExe' pkgs.systemd "systemctl"} try-restart livesync-${name}.service";
              };
            };
          }) enabled
        );

        systemd.timers = lib.mkMerge (
          lib.mapAttrsToList (name: _: {
            "obsidian-history-${name}" = {
              wantedBy = [ "timers.target" ];
              timerConfig.OnCalendar = "*:0/5";
            };
            "livesync-watchdog-${name}" = {
              wantedBy = [ "timers.target" ];
              timerConfig.OnCalendar = "*:2/15";
            };
            "livesync-restart-${name}" = {
              wantedBy = [ "timers.target" ];
              timerConfig.OnCalendar = "*-*-* 04:20:00";
            };
          }) enabled
        );
      };
    };
}
