# OpenRig in microVMs (docs/manual.md "OpenRig"): one microVM per instance (personal,
# later work), each with its own kernel, /home and provider logins. Its agents
# run with full permissions, so nothing they can reach may matter: not Hermes's
# tokens on the host, not the other instance, not the LAN.
#
# The host forwards and NATs each guest with Hermes's egress policy on Stygies
# (machines/stygies/network.nix): DNS to the LAN resolvers, Cerberus 443/2222
# (the forges, ncps), and the internet. The rest of RFC 1918 (the other
# instances included) and IPv6 are dropped, and a guest can open nothing on the
# host.
#
# On the forge each instance is its own restricted account, `rig-<name>`
# (tofunix, taghmata/_tofunix/scriptorium/forge-cerberus.nix): read on the
# repos Hermes works on, pull requests by AGit push, and its runs wait for an
# Approve click. Never give a guest the owner's key or token: on Forgejo 15 the
# owner can push past required checks and force-merge, so branch protection
# only bounds a non-owner. The account's SSH key is a Clan var here on the
# host, handed to the guest as a systemd credential; so is its Forgejo token,
# which tofunix mints and the owner copies into a var (docs/manual.md "OpenRig").
#
# OpenRig runs from the store package (_openrig/package.nix); the rig user, its
# tools and the daemon's unit are in _openrig/guest.nix. The trial's npm
# install in ~/.npm-global stays on disk, behind it on PATH, until the live
# `starter` rig no longer names it (docs/manual.md "OpenRig", migration).
{ self, ... }:
{
  flake.nixosModules.openrig =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (lib) mkOption types;
      inherit (self.lib) hosts lan;
      cfg = config.services.imperium.openrig;
      hostConfig = config;
      system = pkgs.stdenv.hostPlatform.system;
      # The cerberus forge: SSH on 2222 (Forgejo's built-in server).
      forge = (import ../../machines/ryza/_coder-projects.nix).forges.cerberus;
      # Forgejo's RSA host key, pinned for Hermes on this host
      # (hermes-forgejo-bot.nix); the guests pin the same one.
      forgeHostKey = hostConfig.programs.ssh.knownHosts.forgejo-cerberus.publicKey or null;
      keyGenerator = name: "openrig-${name}-forgejo-ssh";
      claudeGenerator = name: "openrig-${name}-claude-token";
      tokenGenerator = name: "openrig-${name}-forgejo-token";
      piKeys = hostConfig.clan.core.vars.generators.pi-api-keys.files;
      tokenFile = name: hostConfig.clan.core.vars.generators.${tokenGenerator name}.files.token.path;
      # Where the guest keeps the Claude token: tmpfs, so never on /home's disk.
      claudeEnv = "/run/rig/claude.env";
      account = name: "rig-${name}";

      vmName = name: "rig-${name}";
      # The index keeps the name under IFNAMSIZ whatever the instance is called.
      tap = instance: "vm-rig${toString instance.index}";
      subnet = instance: "10.98.${toString instance.index}";
      mac =
        instance:
        "02:00:00:52:49:${lib.fixedWidthString 2 "0" (lib.toLower (lib.toHexString instance.index))}";
      taps = lib.concatMapStringsSep ", " (i: ''"${tap i}"'') (lib.attrValues cfg.instances);
      subnets = lib.concatMapStringsSep ", " (i: "${subnet i}.0/24") (lib.attrValues cfg.instances);
      resolvers = lib.concatStringsSep ", " lan.resolvers;
      orcaInstances = lib.filter (i: i.orca.enable) (lib.attrValues cfg.instances);
      # One rule per instance that runs Orca; `rule` gets its clients, guest and port.
      orcaRules =
        rule:
        lib.concatMapStrings (
          i: rule (lib.concatStringsSep ", " i.orca.clients) "${subnet i}.2" (toString i.orca.port) + "\n"
        ) orcaInstances;

      guest =
        name: instance:
        let
          stateDir = "${hostConfig.microvm.stateDir}/${vmName name}";
          storeImage = "${stateDir}/nix-store.img";
        in
        {
          imports = [ (import ./_openrig/guest.nix { inherit self claudeEnv; }) ];
          # Every instance `openrig.*` option as it is, and who the agents
          # are on the forge (the rules text and the `fj` login).
          services.imperium.openrigGuest = instance.openrig // {
            orca = {
              inherit (instance.orca)
                enable
                port
                repos
                workers
                bots
                ;
              pairingAddress = hosts.${hostConfig.networking.hostName}.ip;
            };
            identity = {
              account = account name;
              forgeHost = forge.host;
              forgeSshPort = forge.sshPort;
            };
          };

          networking.hostName = vmName name;
          system.stateVersion = hostConfig.system.stateVersion;
          time.timeZone = hostConfig.time.timeZone;
          i18n.defaultLocale = hostConfig.i18n.defaultLocale;

          microvm = {
            hypervisor = "qemu";
            inherit (instance) vcpu;
            mem = instance.memory * 1024;
            shares = [
              {
                tag = "ro-store";
                source = "/nix/store";
                mountPoint = "/nix/.ro-store";
                proto = "virtiofs";
                readOnly = true;
              }
            ];
            # The Nix database lives on the tmpfs root, so a store overlay that
            # outlived it would hold paths Nix no longer knows. Start each boot
            # with an empty overlay; ncps has whatever the agents built before.
            writableStoreOverlay = "/nix/.rw-store";
            preStart = lib.mkBefore "rm -f ${lib.escapeShellArg storeImage}";
            volumes = [
              {
                image = storeImage;
                label = "nix-store";
                mountPoint = "/nix/.rw-store";
                size = instance.storeGiB * 1024;
              }
              {
                image = "${stateDir}/var.img";
                label = "var";
                mountPoint = "/var";
                size = instance.varGiB * 1024;
              }
              {
                image = "${stateDir}/home.img";
                label = "home";
                mountPoint = "/home";
                size = instance.homeGiB * 1024;
              }
            ];
            interfaces = [
              {
                type = "tap";
                id = tap instance;
                mac = mac instance;
              }
            ];
            # The forge account's key, read by QEMU (as microvm) on the host and
            # passed in over fw_cfg; it never sits on a shared directory.
            credentialFiles = {
              forgejo-ssh = hostConfig.clan.core.vars.generators.${keyGenerator name}.files."id_ed25519".path;
              # The instance's `claude setup-token` token (docs/manual.md "OpenRig").
              claude-token = hostConfig.clan.core.vars.generators.${claudeGenerator name}.files.token.path;
            }
            // lib.optionalAttrs instance.orca.enable {
              # Qwen and DeepSeek, for omp (_openrig/orca.nix).
              orca-qwen-key = piKeys."qwen-api-key".path;
              orca-deepseek-key = piKeys."deepseek-api-key".path;
            }
            // lib.optionalAttrs (tokenFile name != "/no-such-path") {
              # The account's Forgejo token (docs/manual.md "OpenRig", Forgejo token).
              # Only once the var exists: clan points a missing one at
              # /no-such-path, which QEMU can't open, so the VM wouldn't
              # start. Without it the guest has no Forgejo login.
              forgejo-token = tokenFile name;
            };
          };

          # PID 1 imports VM credentials from fw_cfg before udev would load the
          # driver (=m in this kernel), so load it in the initrd.
          boot.initrd.kernelModules = [ "qemu_fw_cfg" ];
          # Copied into ~rig at every boot, so a rotated key lands on restart.
          # The agents run as rig and can read it: the account is the bound.
          systemd.services.rig-forgejo-key = {
            description = "Install the forge account's SSH key for rig";
            wantedBy = [ "multi-user.target" ];
            after = [ "local-fs.target" ];
            # Before rig's lingering user manager, so the daemon's agents have it.
            before = [ "user@1000.service" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ImportCredential = "forgejo-ssh";
            };
            script = ''
              install -d -m 0700 -o rig -g users /home/rig/.ssh
              install -m 0600 -o rig -g users "$CREDENTIALS_DIRECTORY/forgejo-ssh" /home/rig/.ssh/forgejo_ed25519
            '';
          };
          # Claude Code reads CLAUDE_CODE_OAUTH_TOKEN, so no /login in the guest:
          # every rig process (the daemon, its tmux seats, SSH logins) gets it
          # from this file. Rewritten at every boot from the credential, so a
          # rotated var lands on a VM restart.
          systemd.services.rig-claude-token = {
            description = "Install the Claude Code token for rig";
            wantedBy = [ "multi-user.target" ];
            before = [ "user@1000.service" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ImportCredential = "claude-token";
            };
            script = ''
              # All whitespace: a token copied from a wrapped terminal line
              # carries a space where it wrapped.
              token=$(tr -d '[:space:]' < "$CREDENTIALS_DIRECTORY/claude-token")
              if ! printf '%s' "$token" | grep -qE '^sk-ant-oat01-[A-Za-z0-9_-]+$'; then
                echo "the claude-token credential is not a setup-token (sk-ant-oat01-...)" >&2
                exit 1
              fi
              install -d -m 0700 -o rig -g users ${dirOf claudeEnv}
              umask 077
              printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$token" > ${claudeEnv}.tmp
              chown rig:users ${claudeEnv}.tmp
              mv ${claudeEnv}.tmp ${claudeEnv}
            '';
          };
          programs.ssh = {
            knownHosts.forgejo-cerberus = {
              hostNames = [ "[${forge.host}]:${toString forge.sshPort}" ];
              publicKey = forgeHostKey;
            };
            extraConfig = ''
              Host ${forge.host}
                Port ${toString forge.sshPort}
                User forgejo
                IdentityFile ~/.ssh/forgejo_ed25519
                IdentitiesOnly yes
                StrictHostKeyChecking yes
            '';
          };
          # Commits carry the account, and https remotes go over SSH with its key.
          programs.git = {
            enable = true;
            config = {
              user = {
                name = account name;
                email = "${account name}@${forge.host}";
              };
              url."${forge.gitBase}/".insteadOf = "https://${forge.host}/";
            };
          };
          # virtiofsd --readonly enforces this on the host; make the guest mount
          # flag truthful too. Last, so it overrides "defaults" (rw).
          fileSystems."/nix/.ro-store".options = lib.mkAfter [ "ro" ];
          # Activation creates the home directories and /var/lib/nixos before
          # systemd mounts anything, so both volumes come up in the initrd.
          fileSystems."/home".neededForBoot = true;
          fileSystems."/var".neededForBoot = true;

          networking = {
            useNetworkd = true;
            useDHCP = false;
            # As on the host: the forges and ncps through Cerberus's guard.
            hosts.${hosts.cerberus.ip} = hostConfig.networking.hosts.${hosts.cerberus.ip} or [ ];
          };
          systemd.network.networks."10-uplink" = {
            matchConfig.MACAddress = mac instance;
            address = [ "${subnet instance}.2/24" ];
            gateway = [ "${subnet instance}.1" ];
            dns = lan.resolvers;
            networkConfig = {
              IPv6AcceptRA = false;
              LinkLocalAddressing = "no";
            };
          };
          services.resolved.settings.Resolve.FallbackDNS = [ ];

          services.openssh = {
            enable = true;
            settings = {
              PasswordAuthentication = false;
              KbdInteractiveAuthentication = false;
              PermitRootLogin = "prohibit-password";
            };
            # On the persistent /var, so the host key survives a restart.
            hostKeys = [
              {
                path = "/var/lib/ssh/ssh_host_ed25519_key";
                type = "ed25519";
              }
            ];
          };
          services.journald.settings.Journal.Storage = "persistent";

          users.mutableUsers = false;
          users.users.root.openssh.authorizedKeys.keys = instance.authorizedKeys;
          users.users.rig.openssh.authorizedKeys.keys = instance.authorizedKeys;
          users.users.orca = lib.mkIf instance.orca.enable {
            openssh.authorizedKeys.keys = instance.authorizedKeys;
          };

          nix.settings = {
            experimental-features = [
              "nix-command"
              "flakes"
              "pipe-operators"
            ];
            # The host's lists already end in cache.nixos.org; don't add it twice.
            substituters = lib.mkForce hostConfig.nix.settings.substituters;
            trusted-public-keys = lib.mkForce hostConfig.nix.settings.trusted-public-keys;
          };
          zramSwap = {
            enable = true;
            algorithm = "zstd";
            memoryPercent = 50;
          };
        };
    in
    {
      imports = [
        self.inputs.microvm.nixosModules.host
        self.nixosModules.pi-api-keys
      ];

      options.services.imperium.openrig.instances = mkOption {
        default = { };
        description = "OpenRig microVMs on this host, by name (the VM is rig-<name>).";
        type = types.attrsOf (
          types.submodule {
            options = {
              index = mkOption {
                type = types.ints.between 1 254;
                description = "Unique per host: the tap vm-rig<index> and the subnet 10.98.<index>.0/24.";
              };
              vcpu = mkOption {
                type = types.ints.positive;
                default = 4;
              };
              # Stygies has 15 GiB for Hermes, its builds and every guest, and
              # QEMU keeps what a guest has touched (no balloon); the guest has
              # zram on top. Raise it only with the host's headroom in mind.
              memory = mkOption {
                type = types.ints.positive;
                default = 6;
                description = "Guest memory in GiB.";
              };
              homeGiB = mkOption {
                type = types.ints.positive;
                default = 50;
              };
              varGiB = mkOption {
                type = types.ints.positive;
                default = 10;
              };
              storeGiB = mkOption {
                type = types.ints.positive;
                default = 30;
                description = "The writable store overlay, emptied at every start.";
              };
              openrig = {
                package = mkOption {
                  type = types.package;
                  default = self.packages.${system}.openrig;
                  defaultText = lib.literalExpression "self.packages.\${system}.openrig";
                  description = "The OpenRig package the guest runs (docs/manual.md \"OpenRig\", upgrades).";
                };
                allowDowngradeFrom = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  example = "0.7.31";
                  description = ''
                    The newer version the guest last ran that `package` may
                    replace: one rollback (docs/manual.md "OpenRig"), then drop it.
                    Without it the daemon refuses to start on an older package.
                  '';
                };
              }
              # settings, providers, routerLine, humans, gitExcludes, forgejo,
              # culture, mcpServers, allowances, seatTools, devenv: handed to
              # the guest as they are.
              // import ./_openrig/options.nix { inherit lib pkgs; };
              orca = {
                enable = lib.mkEnableOption "Orca's server in this guest (docs/manual.md \"Orca (HOM-216)\")";
                port = mkOption {
                  type = types.port;
                  default = 6768;
                  description = "Its port, in the guest and on this host. Unique per host.";
                };
                clients = mkOption {
                  type = types.nonEmptyListOf types.str;
                  example = [ "192.168.1.46" ];
                  description = "The LAN addresses that may reach it; nobody else can.";
                };
              }
              // import ./_openrig/orca-options.nix { inherit lib; };
              authorizedKeys = mkOption {
                type = types.listOf types.str;
                default = config.users.users.root.openssh.authorizedKeys.keys;
                defaultText = lib.literalExpression "config.users.users.root.openssh.authorizedKeys.keys";
                description = "Keys for the guest's rig and root users.";
              };
            };
          }
        );
      };

      config = lib.mkMerge [
        # The host module turns itself on when imported.
        { microvm.host.enable = lib.mkDefault (cfg.instances != { }); }
        # QEMU reads them to pass them in, like the other credentials.
        (lib.mkIf (orcaInstances != [ ]) {
          clan.core.vars.generators.pi-api-keys.files = {
            "qwen-api-key".owner = "microvm";
            "deepseek-api-key".owner = "microvm";
          };
        })
        (lib.mkIf (cfg.instances != { }) {
          assertions = [
            {
              assertion = config.networking.nftables.enable;
              message = "services.imperium.openrig needs networking.nftables.";
            }
            {
              assertion =
                let
                  indexes = lib.mapAttrsToList (_: i: i.index) cfg.instances;
                in
                lib.length indexes == lib.length (lib.unique indexes);
              message = "services.imperium.openrig: instance indexes must be unique.";
            }
            {
              assertion =
                let
                  ports = map (i: i.orca.port) orcaInstances;
                in
                lib.length ports == lib.length (lib.unique ports);
              message = "services.imperium.openrig: Orca ports must be unique.";
            }
            {
              assertion = forgeHostKey != null;
              message = "services.imperium.openrig pins the forge's host key from programs.ssh.knownHosts.forgejo-cerberus (hermes-forgejo-bot).";
            }
          ];

          clan.core.vars.generators =
            lib.concatMapAttrs (name: _: {
              # `claude setup-token` on the PC, signed into this instance's
              # account. The hidden prompt has mangled long tokens, so paste it:
              #   wl-paste | clan vars set stygies openrig-<name>-claude-token/token
              ${claudeGenerator name} = {
                prompts.token = {
                  description = "`claude setup-token` for OpenRig ${name} (sk-ant-oat01-...)";
                  type = "hidden";
                };
                files.token = {
                  owner = "microvm";
                  group = "kvm";
                  mode = "0400";
                };
                runtimeInputs = [
                  pkgs.coreutils
                  pkgs.gnugrep
                ];
                script = ''
                  token=$(tr -d '[:space:]' < "$prompts/token")
                  if ! printf '%s' "$token" | grep -qE '^sk-ant-oat01-[A-Za-z0-9_-]+$'; then
                    echo "not a claude setup-token (expected sk-ant-oat01-...)" >&2
                    exit 1
                  fi
                  printf '%s' "$token" > "$out/token"
                '';
              };
              # The instance account's Forgejo token. tofunix mints it
              # (forge-cerberus.nix, gitea_token.rig-<name>) and exports it as
              # `rig_<name>_forgejo_token`; the value reaches this var through
              # `clan vars set`, never a prompt:
              #   t=$(nix run .#tofunix -- output -raw rig_<name>_forgejo_token) && [ -n "$t" ] \
              #     && printf %s "$t" | clan vars set stygies openrig-<name>-forgejo-token/token
              # (`clan vars set` stores what it reads and commits the var.) This
              # script only runs for `clan vars generate`; it writes an empty
              # placeholder so the file always exists. Until the value is set the
              # guest has no Forgejo login, and a deploy doesn't stop to ask.
              # The guest checks it either way.
              ${tokenGenerator name} = {
                files.token = {
                  owner = "microvm";
                  group = "kvm";
                  mode = "0400";
                };
                # rotate: `nix run .#tofunix -- apply -replace=gitea_token.rig-<name>`,
                # then set the var again and deploy stygies (restart the VM).
                script = ''
                  # Empty placeholder: the value is set from tofunix. Never an
                  # empty file, though: QEMU passes it over fw_cfg and the guest
                  # strips the newline.
                  printf '%s\n' "" > "$out/token"
                '';
              };
            }) cfg.instances
            // lib.mapAttrs' (
              name: _:
              lib.nameValuePair (keyGenerator name) {
                # QEMU reads it to pass it in (credentialFiles); nothing else on
                # the host needs it.
                files."id_ed25519" = {
                  owner = "microvm";
                  group = "kvm";
                  mode = "0400";
                };
                files."id_ed25519.pub".secret = false;
                runtimeInputs = [ pkgs.openssh ];
                script = ''
                  ssh-keygen -q -t ed25519 -N "" -C ${account name}@stygies -f "$out/id_ed25519"
                '';
              }
            ) cfg.instances;

          # If the host runs out of memory, a Hermes build is cheaper to lose
          # than a guest with a night of agent work in it.
          systemd.services = lib.mapAttrs' (
            name: _:
            lib.nameValuePair "microvm@${vmName name}" {
              overrideStrategy = "asDropin";
              serviceConfig.OOMScoreAdjust = -500;
            }
          ) cfg.instances;

          microvm.vms = lib.mapAttrs' (
            name: instance:
            lib.nameValuePair (vmName name) {
              # A deploy must not kill agents working overnight: restart the VM
              # by hand (`systemctl restart microvm@rig-<name>`) to apply changes.
              restartIfChanged = false;
              config.imports = [ (guest name instance) ];
            }
          ) cfg.instances;

          boot.kernel.sysctl."net.ipv4.conf.all.forwarding" = true;
          systemd.network.networks = lib.mapAttrs' (
            _: instance:
            lib.nameValuePair "20-${tap instance}" {
              matchConfig.Name = tap instance;
              address = [ "${subnet instance}.1/24" ];
              networkConfig = {
                ConfigureWithoutCarrier = true;
                IPv6AcceptRA = false;
                LinkLocalAddressing = "no";
              };
              linkConfig.RequiredForOnline = "no";
            }
          ) cfg.instances;

          networking.nftables.tables.openrig = {
            family = "inet";
            content = ''
              # Before the NixOS firewall: a guest opens nothing on the host.
              chain input {
                type filter hook input priority filter - 1; policy accept;
                iifname { ${taps} } ct state { established, related } accept
                iifname { ${taps} } counter drop
              }

              # Decides the guests' traffic only; anything else stygies may
              # forward later (a container, another VM) is left to its own rules.
              chain forward {
                type filter hook forward priority filter; policy accept;
                iifname { ${taps} } ct state { established, related } accept
                oifname { ${taps} } ct state { established, related } accept
                iifname { ${taps} } jump guest_egress
                ${orcaRules (
                  c: g: p:
                  "ip saddr { ${c} } ip daddr ${g} tcp dport ${p} accept"
                )}
                # Nothing else opens a connection into a guest.
                oifname { ${taps} } counter drop
              }

              # As Hermes's restricted_egress (machines/stygies/network.nix).
              chain guest_egress {
                ip daddr { ${resolvers} } udp dport 53 accept
                ip daddr { ${resolvers} } tcp dport 53 accept
                ip daddr ${hosts.cerberus.ip} tcp dport { 443, 2222 } accept
                ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } counter drop
                meta nfproto ipv6 counter drop
                accept
              }

              # Orca's server, for its clients only.
              chain prerouting {
                type nat hook prerouting priority dstnat; policy accept;
                ${orcaRules (
                  c: g: p:
                  "ip saddr { ${c} } ip daddr ${
                    hosts.${config.networking.hostName}.ip
                  } tcp dport ${p} dnat ip to ${g}:${p}"
                )}
              }

              chain postrouting {
                type nat hook postrouting priority srcnat; policy accept;
                ip saddr { ${subnets} } oifname != { ${taps} } masquerade
              }
            '';
          };
        })
      ];
    };
}
