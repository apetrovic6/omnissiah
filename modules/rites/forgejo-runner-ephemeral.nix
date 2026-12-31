{
  self,
  config,
  ...
}:
let
  inherit (config.noosphere) domain;
in
{
  perSystem =
    { pkgs, lib, ... }:
    {
      packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        forgejo-dispatcher = pkgs.callPackage ./forgejo-dispatcher/_package.nix { };
        forgejo-slotctl = pkgs.callPackage ./forgejo-slotctl/_package.nix { };
      };
    };

  # Shared by the base-tagged NixOS machines. Assign the inventory and pools
  # here so changing the dispatcher host moves the whole role at once.
  flake.nixosModules.forgejo-ephemeral-fleet =
    args@{
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (config.networking) hostName;
      # Fixtures supply the same replacement fleet data to each evaluation
      # via specialArgs (also read by the guard's Caddy, proxy.nix). Machine
      # modules cannot override these settings.
      fleet = args.ciDispatcher or self.lib.ciDispatcher;
      nodes = args.ciNodes or self.lib.ciNodes;
      inherit (self.lib) sccacheCiKey;
      inventory = lib.mapAttrs (
        _: entry: if fleet.remote then entry // { dispatcher = fleet.host; } else entry
      ) (args.ciSlots or self.lib.ciSlots);
      cfg = config.services.imperium.forgejoEphemeral;
      hostsSlots = builtins.hasAttr hostName inventory;
      dispatches = if fleet.remote then hostName == fleet.host else hostsSlots;
      active = hostsSlots || dispatches;
      # HOM-32 PR 12 (docs/manual.md "Ryza takeover"): the user pools serve `nix`
      # for the owner's whole queue (_ci-slots.nix). PR 16 dropped the
      # `nix-vm` and `nix-eph` aliases: nothing serves them any more.
      takeover = fleet.takeover or false;
      takeoverLabels = [ "nix" ];
      nodeChecks = lib.concatLists (
        lib.mapAttrsToList (
          machine: state:
          let
            trusted =
              fleet.trustedJobs
              && state.trustedEgress
              && (!state.slotsEnabled || (inventory.${machine}.egress.trusted or null) != null);
          in
          lib.optionals (hostName == machine || (dispatches && state.slotsEnabled)) [
            {
              assertion = !state.slotsEnabled || (fleet.remote && takeover && builtins.hasAttr machine inventory);
              message = "forgejoEphemeral: ${machine} large slots require the remote Ryza takeover fleet.";
            }
            {
              assertion = !state.slotsEnabled || trusted || state.untrustedTakeover;
              message = "forgejoEphemeral: ${machine}'s large slot requires dispatcher.trustedJobs and node trustedEgress, or untrustedTakeover = true: Machines builds do not upload to ncps (Confirm fails on a miss), untrusted jobs stop after 90 min, and trusted endpoints including zot and ntfy are denied.";
            }
          ]
        ) nodes
      );
      largeActive = lib.any (state: state.slotsEnabled) (builtins.attrValues nodes);
      workstationChecks = lib.concatLists (
        lib.mapAttrsToList (
          machine: entry:
          lib.concatLists (
            lib.mapAttrsToList (
              slot: spec:
              lib.optionals
                (
                  ((spec.class or null) == "workstation" || machine == "phalanx")
                  && (hostName == machine || dispatches)
                )
                [
                  {
                    assertion = fleet.remote && takeover;
                    message = "forgejoEphemeral: workstation slot ${slot} on ${machine} requires the remote takeover fleet.";
                  }
                  {
                    assertion =
                      (spec.trustedOnly or false) && fleet.trustedJobs && (entry.egress.trusted or null) != null;
                    message = "forgejoEphemeral: workstation slot ${slot} on ${machine} must set trustedOnly = true and requires trustedJobs and egress.trusted.";
                  }
                ]
            ) (entry.slots or { })
          )
        ) inventory
      );
      # manjo/omnissiah is in that queue, and machines.yml's 5 h builds,
      # pushes and ntfy can't run in an untrusted 90-minute slot: it must be
      # off the served labels (PR 11 moves it to nix-machines). Only this one
      # file: another omnissiah workflow on a slot label just runs in a slot,
      # and must not make the dispatcher and slot hosts undeployable.
      # Fixtures pass their own text (specialArgs.ciMachinesWorkflow, null =
      # missing).
      machinesPath = "${self}/.forgejo/workflows/machines.yml";
      machinesYml =
        args.ciMachinesWorkflow
          or (if builtins.pathExists machinesPath then builtins.readFile machinesPath else null);
      machinesLines = lib.splitString "\n" (
        builtins.replaceStrings [ "\r" ] [ "" ] (if machinesYml == null then "" else machinesYml)
      );
      # Only `runs-on: <label>` (optionally `- ` and a comment) is understood.
      # Any other line naming runs-on, or a quoted key with an escape (it could
      # spell runs-on), fails closed, so YAML this can't read (lists, block
      # scalars, flow mappings, aliases, expressions) is refused. A merge key
      # copies a mapping whose own runs-on line is checked here too.
      strictRunsOn = line: builtins.match "[ ]*(- )?runs-on: ([A-Za-z0-9._-]+)[ ]*(#.*)?" line;
      unreadable =
        line:
        strictRunsOn line == null
        && (lib.hasInfix "runs-on" line || builtins.match "[ ]*(- )?[\"'][^\"']*\\\\.*" line != null);
      machinesLabels = lib.concatMap (
        line:
        let
          m = strictRunsOn line;
        in
        lib.optional (m != null) (builtins.elemAt m 1)
      ) machinesLines;
      machinesUnreadable = lib.concatLists (
        lib.imap1 (n: line: lib.optional (unreadable line) (toString n)) machinesLines
      );
      machinesOnSlots = lib.intersectLists machinesLabels takeoverLabels;
      takeoverHosts = builtins.attrNames (
        lib.filterAttrs (machine: _: !(builtins.hasAttr machine nodes)) inventory
      );
      repo = owner: name: { inherit owner name; };
    in
    {
      imports = [ self.nixosModules.forgejo-runner-ephemeral ];

      options.services.imperium.forgejoEphemeral.remoteDispatcher = lib.mkOption {
        type = lib.types.attrs;
        readOnly = true;
        default = fleet;
        description = "Shared dispatcher settings from modules/rites/_ci-slots.nix.";
      };

      config = lib.mkMerge [
        { services.imperium.forgejoEphemeral.inventory = lib.mkDefault inventory; }
        { assertions = nodeChecks ++ workstationChecks; }
        (lib.mkIf active {
          services.imperium.forgejoEphemeral.enable = true;
          services.imperium.forgejoEphemeral.trustedJobs.enable = lib.mkDefault fleet.trustedJobs;
        })
        (lib.mkIf dispatches {
          assertions = [
            {
              # Since HOM-32 PR 14 only the large node slots serve
              # nix-machines; no host runner is left to. Without one, every
              # Machines job waits until Forgejo cancels it after 24 h.
              assertion = largeActive || !(builtins.elem "nix-machines" machinesLabels);
              message = "forgejoEphemeral: machines.yml uses nix-machines but no node slot is enabled (_ci-slots.nix `nodes`): nothing serves it, and every Machines job would wait until Forgejo cancels it after 24 h.";
            }
          ];
        })
        (lib.mkIf (fleet.remote && active) {
          assertions = [
            {
              assertion = cfg.enable && cfg.inventory == inventory && cfg.trustedJobs.enable == fleet.trustedJobs;
              message = "forgejoEphemeral: the remote dispatcher and slot hosts must use the shared fleet inventory and trust gate.";
            }
            {
              assertion =
                builtins.hasAttr fleet.host self.lib.hosts
                && !builtins.hasAttr fleet.host inventory
                && lib.all (tag: builtins.elem tag (self.clan.inventory.machines.${fleet.host}.tags or [ ])) [
                  "base"
                  "nixos"
                ];
              message = "forgejoEphemeral: choose a base-tagged dispatcher with a chart address, separate from the slot hosts.";
            }
          ];
        })
        (lib.mkIf (takeover && active) {
          assertions = [
            {
              assertion = fleet.remote;
              message = "forgejoEphemeral: the takeover needs the remote dispatcher (HOM-32 PR 7), so the slot host keeps no PAT or pool.";
            }
            {
              # The inventory decision (docs/manual.md "Ryza takeover"). A `nix` job
              # breaks untrusted: pilot's master publish (zot is reachable
              # from the trusted source only). Turning trust or trusted egress
              # off later needs only the acknowledgement, never a code edit.
              assertion =
                fleet.untrustedTakeover or false
                || (
                  fleet.trustedJobs
                  && lib.all (machine: (inventory.${machine}.egress.trusted or null) != null) takeoverHosts
                );
              message = "forgejoEphemeral: taking `nix` requires dispatcher.trustedJobs with egress.trusted on every slot host (${lib.concatStringsSep ", " takeoverHosts}), or untrustedTakeover = true: untrusted, pilot's master publish to zot fails and slot-run master builds don't reach ncps (docs/manual.md \"Ryza takeover\").";
            }
            {
              assertion = machinesYml != null && machinesUnreadable == [ ] && machinesOnSlots == [ ];
              message =
                "forgejoEphemeral: the takeover dispatches manjo/omnissiah's whole queue, so machines.yml must be readable and off ${lib.concatStringsSep "/" takeoverLabels} (HOM-32 PR 11: nix-machines); "
                + (
                  if machinesYml == null then
                    ".forgejo/workflows/machines.yml is missing."
                  else if machinesUnreadable != [ ] then
                    "unreadable runs-on form on line ${lib.concatStringsSep ", " machinesUnreadable}; use `runs-on: <label>`."
                  else
                    "it runs on ${lib.concatStringsSep ", " machinesOnSlots}."
                );
            }
            {
              # The build-only plan evaluates the fleet on Ryza's 8 GiB
              # `nix-planner` slot (HOM-215). The update and build jobs stay
              # on the large slots' nix-machines.
              assertion =
                !largeActive
                || lib.all (
                  label:
                  builtins.elem label [
                    "nix-machines"
                    "nix-planner"
                  ]
                ) (lib.unique machinesLabels);
              message = "forgejoEphemeral: every Machines job must use nix-machines (large slots) or nix-planner (Ryza's 8 GiB slot) when large node slots are enabled.";
            }
          ];
        })
        (lib.mkIf (fleet.remote && dispatches && (fleet.sccacheCi or false)) {
          # Provision independently of pool activation and trustedJobs.
          clan.core.vars.generators.${sccacheCiKey.generatorName} = import ./_sccache-garage-key.nix {
            inherit lib pkgs;
            inherit (sccacheCiKey) generatorName importSecret;
            ageKey = config.noosphere.agePublicKey;
          };
        })
        (lib.mkIf (fleet.sccacheCiRo or false) {
          assertions = [
            {
              assertion = (fleet.remote or false) && (fleet.sccacheCi or false);
              message = "forgejoEphemeral: dispatcher.sccacheCiRo requires remote dispatch and dispatcher.sccacheCi.";
            }
            {
              assertion =
                sccacheCiKey.generatorName != sccacheCiKey.roGeneratorName
                && sccacheCiKey.importSecret != sccacheCiKey.roImportSecret;
              message = "forgejoEphemeral: sccache-ci RW and RO keys must use distinct generators and import secrets.";
            }
          ];
        })
        (lib.mkIf (fleet.remote && dispatches && (fleet.sccacheCi or false) && (fleet.sccacheCiRo or false))
          {
            clan.core.vars.generators.${sccacheCiKey.roGeneratorName} = import ./_sccache-garage-key.nix {
              inherit lib pkgs;
              generatorName = sccacheCiKey.roGeneratorName;
              importSecret = sccacheCiKey.roImportSecret;
              ageKey = config.noosphere.agePublicKey;
              exportAccessKeyId = true;
            };
          }
        )
        (lib.mkIf dispatches (
          let
            sccacheRoDefault =
              (fleet.sccacheCiRo or false)
              && (fleet.sccacheCi or false)
              && (fleet.trustedJobs or false)
              && lib.all (entry: (entry.egress.trusted or null) != null) (builtins.attrValues inventory);
          in
          {
            services.imperium.forgejoEphemeral.pools = {
              # Repo ids from the forges' API (anonymous, 2026-11-26). A trusted
              # repo also needs docs/manual.md's branch protection, or its runs
              # stay untrusted (the dispatcher checks on every resolution).
              ugalabugala = {
                forge = "ugalabugala";
                scope.user = "manjo";
                # Every repo it dispatches (rust-app-template, pilot, fishing, nopresh,
                # omnissiah, cuda-packages) is public, checked 2026-12-07. That is the
                # precondition for read-write sccache-ci, which untrusted jobs can read.
                # A private repo added here means publicRepos = false and its own bucket.
                publicRepos = true;
                # The CI-only sccache bucket (HOM-65) whenever the fleet provisions
                # it and has its prerequisites (trusted jobs, trusted egress on every
                # slot host): trusted runs only, after the trust recheck. Every trusted repo
                # below is manjo's (all public), one trust domain; their trusted job code can
                # read the cache key.
                sccache = {
                  enable = lib.mkDefault (
                    (fleet.sccacheCi or false)
                    && (fleet.trustedJobs or false)
                    && lib.all (entry: (entry.egress.trusted or null) != null) (builtins.attrValues inventory)
                  );
                  readOnly.enable = lib.mkDefault sccacheRoDefault;
                };
                labels = if takeover then takeoverLabels else [ "nix-eph" ];
                dispatch = if takeover then "owner" else [ 9 ];
                trust = {
                  repos = {
                    # The nightly advisories run (schedule) uploads and gets the CI
                    # sccache key like a push. Safe under the trust precondition:
                    # master takes pushes and merges by manjo alone (tofunix
                    # forge-cerberus.nix `repos.rust-app-template`).
                    "9" =
                      repo "manjo" "rust-app-template"
                      // {
                        pullRequests = true;
                      }
                      // lib.optionalAttrs largeActive { schedules = true; };
                  }
                  // lib.optionalAttrs takeover {
                    # The owner's own PRs upload too (owner, 2026-12-31): without it a
                    # merge rebuilt the dependency layers its PR had just built.
                    "30" = repo "manjo" "pilot" // {
                      pullRequests = true;
                    };
                    "8" = repo "manjo" "fishing";
                    "7" = repo "manjo" "nopresh";
                    # The default-branch cron updates the lock and needs uploads.
                    "1" = repo "manjo" "omnissiah" // lib.optionalAttrs largeActive { schedules = true; };
                    # The workstations' CUDA builds (tofunix
                    # scriptorium/forge-cerberus.nix), built on the large slots
                    # like omnissiah's Machines jobs. Its weekly schedule
                    # re-uploads CUDA paths ncps evicted, which only a trusted
                    # run can do; its master rule (pushes and merges by manjo
                    # alone, like omnissiah's) is what makes trusting
                    # forgejo-actions' schedules safe here.
                    "39" = repo "manjo" "cuda-packages" // lib.optionalAttrs largeActive { schedules = true; };
                  };
                  users = [ "manjo" ];
                };
              };
              noosphere-user = {
                forge = "noosphere";
                scope.user = "manjo";
                sccache.readOnly.enable = lib.mkDefault sccacheRoDefault;
                labels = if takeover then takeoverLabels else [ "nix-eph" ];
                # manjo/auspex, manjo/mushroom-farmer (logios: dispatched as "owner"
                # under takeover, like every repo here)
                dispatch =
                  if takeover then
                    "owner"
                  else
                    [
                      221
                      188
                    ];
              }
              // lib.optionalAttrs takeover {
                trust = {
                  repos = {
                    "221" = repo "manjo" "auspex";
                    "188" = repo "manjo" "mushroom-farmer";
                    # Hermes interface (2026-12-05). Needs docs/manual.md's master rule on
                    # forge.noosphere.uk (merge and push allowlists: manjo only), or
                    # its runs stay untrusted.
                    "234" = repo "manjo" "logios";
                  };
                  users = [ "manjo" ];
                };
              };
              noosphere-org = {
                forge = "noosphere";
                scope.org = "monolith-softworks";
                # Non-public org: may read sccache-ci (RO) but must NEVER get the
                # read-write sccache-ci key (asserted in poolAssertions).
                publicRepos = false;
                sccache.readOnly.enable = lib.mkDefault sccacheRoDefault;
                # `nix` like every slot since HOM-32 PR 16; the gate-off pilot
                # keeps its `nix-eph`.
                labels = if takeover then takeoverLabels else [ "nix-eph" ];
                # This non-public org's entire queue is dispatched untrusted.
                dispatch = "owner";
              };
            };
          }
        ))
      ];
    };

  flake.nixosModules.forgejo-runner-ephemeral =
    args@{
      config,
      lib,
      options,
      pkgs,
      ...
    }:
    let
      inherit (lib) mkOption types;
      cfg = config.services.imperium.forgejoEphemeral;
      inherit (config.networking) hostName;
      fleet = cfg.remoteDispatcher or { };
      inherit (self.lib) sccacheCiKey;
      inventory = cfg.inventory;
      host = inventory.${hostName} or { };
      dispatcherFor = machine: entry: entry.dispatcher or machine;
      sourceDispatcher = dispatcherFor hostName host;
      localSlots = lib.mapAttrs mkSlot (host.slots or { });
      hosted = localSlots != { };
      serves = lib.concatMapAttrs (
        machine: entry:
        lib.optionalAttrs (dispatcherFor machine entry == hostName) (
          lib.mapAttrs (_: _: machine) entry.slots
        )
      ) inventory;
      dispatcherNames = lib.mapAttrsToList (slot: _: "${dispatch}@${slot}") serves;
      dispatching = serves != { };
      remoteClient = lib.any (machine: machine != hostName) (builtins.attrValues serves);
      remoteServer = hosted && sourceDispatcher != hostName;
      sshGenerator = "forgejo-slotctl-ssh";
      dispatch = "forgejo-ephemeral-dispatcher";
      forgeHosts = {
        ugalabugala = "forge.ugalabugala.org";
        noosphere = "forge.noosphere.uk";
      };
      cacheHost = "ncps.noosphere.uk";
      s3Host = "${sccacheCiKey.endpointPrefix}.${domain}";
      credParent = "/run/microvm-credentials";
      runRoot = "/run/forgejo-ephemeral";
      claims = "${runRoot}/claims";
      lockRoot = "/run/forgejo-slotctl";
      poolNamePattern = "[a-z][a-z0-9-]{0,62}";
      forgejoLogin = types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,39}";
      forgejoRepoName = types.addCheck (types.strMatching "[A-Za-z0-9._-]{1,100}") (
        name: name != "." && name != ".."
      );
      pools = builtins.attrValues cfg.pools;
      sccachePools = builtins.filter (pool: pool.sccache.enable) pools;
      sccacheActive = sccachePools != [ ];
      sccacheRoPools = builtins.filter (pool: pool.sccache.readOnly.enable) pools;
      sccacheRoActive = sccacheRoPools != [ ];
      # Compare the same case-insensitive sets as the dispatcher. Each repo's
      # branch policy is checked separately against its pool's pinned users.
      sccacheTrustUsers = map (
        pool: lib.sort builtins.lessThan (lib.unique (map lib.toLower pool.trust.users))
      ) sccachePools;
      sccacheProvisioned = (fleet.remote or false) && (fleet.sccacheCi or false);
      sccacheRoProvisioned = sccacheProvisioned && (fleet.sccacheCiRo or false);
      # Slot hosts have no pool definitions. Prepare their guest and deliver
      # protocol once the fleet prerequisites are present; only the dispatcher
      # opts each pool into receiving the file.
      sccacheSlot = sccacheProvisioned && cfg.trustedJobs.enable && cfg.egressTrustedAddress != null;
      sccacheRoSlot = sccacheSlot && (fleet.sccacheCiRo or false);
      # Keep the existing guest and VM units byte-identical on the pilot.
      # Remote slots and any other label/forge selection need boot credentials.
      fixedPilot =
        !remoteServer
        && lib.length pools == 1
        && (builtins.head pools).forge == "ugalabugala"
        && (builtins.head pools).labels == [ "nix-eph" ];
      userPools = builtins.filter (pool: pool.scope ? user) pools;
      allUnique = values: lib.length values == lib.length (lib.unique values);
      # All scopes on a forge share one PAT. A user scope determines its
      # account; with only org scopes the operator account is manjo.
      forgeSettings = lib.genAttrs (lib.unique (map (pool: pool.forge) pools)) (
        forge:
        let
          userPool = lib.findFirst (pool: pool.forge == forge) null userPools;
        in
        {
          login = if userPool == null then "manjo" else userPool.scope.user;
          hasOrg = lib.any (pool: pool.forge == forge && pool.scope ? org) pools;
          generator = "forgejo-ephemeral-${forge}";
          credential = "forgejo-pat-${forge}";
        }
      );
      writePools =
        {
          labelOverrides ? { },
          extraLabels ? [ ],
          poolFilter ? (_: _: true),
          suffix ? "",
        }:
        pkgs.writeText "${hostName}-forgejo-ephemeral-pools${suffix}.json" (
          builtins.toJSON (
            lib.mapAttrs (
              name: pool:
              {
                inherit (pool)
                  forge
                  scope
                  dispatch
                  maxSlots
                  trust
                  ;
                labels = (labelOverrides.${name} or pool.labels) ++ extraLabels;
                host = forgeHosts.${pool.forge};
                inherit (forgeSettings.${pool.forge}) login;
              }
              // lib.optionalAttrs pool.sccache.enable { sccache = true; }
              // lib.optionalAttrs pool.sccache.readOnly.enable { sccacheReadOnly = true; }
            ) (lib.filterAttrs poolFilter cfg.pools)
          )
        );
      poolsFile = writePools { };
      largePoolsFile = writePools { labelOverrides = fleet.largeLabels or { }; };
      trustedPoolsFile = writePools {
        poolFilter = _: pool: pool.trust.repos != { };
        suffix = "-trusted";
      };
      trustedLargePoolsFile = writePools {
        labelOverrides = fleet.largeLabels or { };
        poolFilter = _: pool: pool.trust.repos != { };
        suffix = "-trusted";
      };
      classPoolsFile =
        slot: machine:
        let
          spec = inventory.${machine}.slots.${slot};
          isLarge = spec.class == "large" || spec.class == "workstation";
          # A slot may add labels of its own (spec.extraLabels) on top of
          # whatever its class serves; only then is a slot-specific pools
          # file needed. Everything else keeps the shared per-class file.
          extra = spec.extraLabels or [ ];
        in
        if extra == [ ] then
          if spec.trustedOnly or false then
            (if isLarge then trustedLargePoolsFile else trustedPoolsFile)
          else if isLarge then
            largePoolsFile
          else
            poolsFile
        else
          writePools {
            labelOverrides = if isLarge then (fleet.largeLabels or { }) else { };
            extraLabels = extra;
            poolFilter = if spec.trustedOnly or false then (_: pool: pool.trust.repos != { }) else (_: _: true);
            suffix = if spec.trustedOnly or false then "-trusted" else "";
          };
      poolAssertions = lib.concatLists (
        lib.mapAttrsToList (
          name: pool:
          let
            scopeKind = if pool.scope ? user then "user" else "org";
            validScope = builtins.attrNames pool.scope == [ scopeKind ];
          in
          [
            {
              assertion = builtins.match poolNamePattern name != null;
              message = "forgejoEphemeral: name of pool ${name} must match ${poolNamePattern}.";
            }
            {
              assertion = validScope;
              message = "forgejoEphemeral: pool ${name} must name exactly one user or org in scope.";
            }
            {
              assertion = pool.labels != [ ] && allUnique pool.labels;
              message = "forgejoEphemeral: pool ${name} must have a nonempty list of unique labels.";
            }
            {
              assertion =
                !validScope
                || lib.all (
                  id:
                  builtins.match "[1-9][0-9]*" id != null
                  && lib.toLower pool.trust.repos.${id}.owner == lib.toLower pool.scope.${scopeKind}
                ) (builtins.attrNames pool.trust.repos);
              message = "forgejoEphemeral: trusted repos for pool ${name} must use canonical positive numeric IDs and belong to the scope owner.";
            }
            {
              # Without users the allowlist would still trust every writer's schedules.
              assertion = pool.trust.repos == { } || pool.trust.users != [ ];
              message = "forgejoEphemeral: pool ${name} lists trusted repos, so trust.users must not be empty.";
            }
            {
              assertion =
                pool.dispatch == "owner"
                || lib.all (
                  id: builtins.match "[1-9][0-9]*" id == null || builtins.elem (lib.toInt id) pool.dispatch
                ) (builtins.attrNames pool.trust.repos);
              message = "forgejoEphemeral: every trusted repo of pool ${name} must also be in its dispatch list.";
            }
            {
              assertion = !pool.sccache.enable || (fleet.remote or false);
              message = "forgejoEphemeral: sccache for pool ${name} requires the remote dispatcher.";
            }
            {
              assertion = !pool.sccache.enable || (fleet.sccacheCi or false);
              message = "forgejoEphemeral: sccache for pool ${name} requires dispatcher.sccacheCi.";
            }
            {
              assertion =
                !pool.sccache.enable
                || (cfg.trustedJobs.enable && pool.trust.repos != { } && pool.trust.users != [ ]);
              message = "forgejoEphemeral: sccache for pool ${name} requires trustedJobs and a pool trust allowlist.";
            }
            {
              assertion =
                !pool.sccache.enable
                || lib.all (machine: trustedSource machine != null) (builtins.attrValues serves);
              message = "forgejoEphemeral: sccache for pool ${name} requires trusted egress on every slot host it serves.";
            }
            {
              assertion = !pool.sccache.enable || pool.publicRepos;
              message = "forgejoEphemeral: sccache for pool ${name} requires publicRepos = true: untrusted jobs read sccache-ci, so non-public pools must use a separate bucket and key if they need cache writes.";
            }
            {
              assertion = !pool.sccache.readOnly.enable || (fleet.remote or false);
              message = "forgejoEphemeral: sccache readOnly for pool ${name} requires the remote dispatcher.";
            }
            {
              assertion =
                !pool.sccache.readOnly.enable || ((fleet.sccacheCi or false) && (fleet.sccacheCiRo or false));
              message = "forgejoEphemeral: sccache readOnly for pool ${name} requires dispatcher.sccacheCi and dispatcher.sccacheCiRo.";
            }
            {
              assertion =
                !pool.sccache.readOnly.enable
                || (
                  cfg.trustedJobs.enable
                  && lib.all (machine: trustedSource machine != null) (builtins.attrValues serves)
                );
              message = "forgejoEphemeral: sccache readOnly for pool ${name} requires trustedJobs and trusted egress on every slot host it serves.";
            }
          ]
        ) cfg.pools
      );
      allSlotSpecs = lib.concatMap (entry: builtins.attrValues entry.slots) (
        builtins.attrValues inventory
      );
      classPoolAssertions = [
        {
          assertion = lib.all (
            pool: !(lib.elem "nix-machines" pool.labels || lib.elem "nix-kvm" pool.labels)
          ) pools;
          message = "forgejoEphemeral: nix-machines and nix-kvm are exclusive to the large class label overrides.";
        }
        {
          # spec.extraLabels is the one per-slot label knob. It must not
          # reintroduce the large-only labels, and it must stay unique.
          assertion = lib.all (
            spec:
            let
              extra = spec.extraLabels or [ ];
            in
            extra == [ ]
            || (
              lib.length (lib.unique extra) == lib.length extra
              && !(lib.elem "nix-machines" extra || lib.elem "nix-kvm" extra)
            )
          ) allSlotSpecs;
          message = "forgejoEphemeral: a slot's extraLabels must be unique and may not include nix-machines or nix-kvm (those stay large-class only).";
        }
      ];
      # The one LAN host guests reach: DNS and HTTPS through its Caddy guard.
      # Fixtures may move it (specialArgs.ciGuard), like the fleet data.
      guardAddress = self.lib.hosts.${args.ciGuard or self.lib.ciGuard}.ip;
      # Every slot SNAT source must be unique and its own chart address:
      # Caddy on the guard tells slots apart only by source.
      egressNames = lib.concatMap (
        entry:
        [ entry.egress.untrusted ]
        ++ lib.optional ((entry.egress.trusted or null) != null) entry.egress.trusted
      ) (builtins.attrValues inventory);
      vipPool = builtins.match "([0-9]+\\.[0-9]+\\.[0-9]+)\\.([0-9]+)-([0-9]+\\.[0-9]+\\.[0-9]+)\\.([0-9]+)" self.lib.vips.pool;
      inVipPool =
        addr:
        let
          parts = builtins.match "([0-9]+\\.[0-9]+\\.[0-9]+)\\.([0-9]+)" addr;
          last = lib.toInt (builtins.elemAt parts 1);
        in
        vipPool != null
        && parts != null
        && builtins.elemAt parts 0 == builtins.elemAt vipPool 0
        && last >= lib.toInt (builtins.elemAt vipPool 1)
        && last <= lib.toInt (builtins.elemAt vipPool 3);
      chartStrings = attrs: builtins.filter builtins.isString (builtins.attrValues attrs);
      egressSourceFree =
        name:
        let
          addr = self.lib.lan.${name};
        in
        !(builtins.elem addr (
          map (host: host.ip) (builtins.attrValues self.lib.hosts)
          ++ chartStrings (builtins.removeAttrs self.lib.lan [ name ])
          ++ chartStrings self.lib.vips
        ))
        && !(inVipPool addr);
      # Names only trusted runs may reach through the guard (docs/manual.md "Trusted
      # slot egress"). Caddy on the guard lists the same six, proxy.nix.
      trustedEgressHosts = [
        s3Host
        # Product image pushes (HOM-121).
        "zot.noosphere.uk"
        "ntfy.ugalabugala.org"
      ];
      egressUnitFor = slot: "forgejo-ephemeral-trusted-egress@${slot}";
      egressCleanupFor = slot: "forgejo-ephemeral-trusted-egress-cleanup@${slot}";
      trustedSource =
        machine:
        let
          name = inventory.${machine}.egress.trusted or null;
        in
        if name == null then null else self.lib.lan.${name};
      allSlotNames = lib.concatMap (entry: builtins.attrNames entry.slots) (
        builtins.attrValues inventory
      );
      # The live pilot keeps its fw_cfg paths. New/remote slots have their own
      # writable credential parent, including the root-only slot run marker.
      slotCredentials =
        slot:
        if hostName == "ryza" && slot == "ryza-eph-1" && !remoteServer then
          credParent
        else
          "${credParent}/forgejo-${slot}";
      # Hide both parts of each other microVM, including stopped legacy guests.
      inaccessibleVMs =
        slot:
        [ "-/persist" ]
        ++
          lib.concatMap
            (
              name:
              let
                local = builtins.hasAttr name localSlots;
                credentials = if local then slotCredentials name else credParent;
              in
              [
                "-${credentials}/${name}"
                "-${config.microvm.stateDir}/${name}"
              ]
              ++ lib.optional local "-${credentials}/${name}-trust"
              ++ lib.optional (credentials != credParent) "-${credentials}"
            )
            (
              builtins.filter (name: name != slot) (
                lib.unique (builtins.attrNames config.microvm.vms ++ (host.legacyVMs or [ ]))
              )
            );
      slotCapabilities = [
        "CAP_CHOWN"
        "CAP_FOWNER"
        "CAP_DAC_OVERRIDE"
      ];
      commonSandbox = {
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        UMask = "0077";
        LimitCORE = 0;
        NoNewPrivileges = true;
      };
      # The job's PATH besides nix. A superset of the shared CI toolset
      # (_ci-toolset.nix, asserted below) in its own order, which the unit
      # already has: reordering would change it for nothing.
      slotToolset =
        pkgs: with pkgs; [
          bash
          cacert
          cargo
          coreutils
          curl
          devenv
          diffutils
          gawk
          git
          gzip
          jq
          mold
          nodejs
          rustc
          stdenv.cc
          gnutar
          util-linux
        ];
      ciToolset = import ./_ci-toolset.nix;
      # Shared with the node SNAT unit (taghmata/node.nix): this host's own
      # interfaces answering ARP don't make an address taken.
      addressProbe = lib.getExe (import ./_address-probe.nix { inherit lib pkgs; });
      # The node SNAT unit's ARP table (taghmata/node.nix `arpTable`); the
      # node-firewall VM test runs the preflight against the real one.
      nodeArpTable = "ci-snat";
      # Per class, in MB/s (10^6 bytes) (docs/manual.md "Lessons from the luna canary",
      # 2026-11-30):
      #   netMBps    each slot's tap, both ways. A relay guard: every slot
      #              download is relayed by ncps (Garage in, Traefik out), so
      #              all slots together load the node holding ncps-0. They
      #              bound each slot's share; all five slots together can
      #              still reach 3 x 30 + 2 x 20 = 130 MB/s there.
      # Sizes are the class's, never a slot's: /var holds the runner's whole
      # state dir (workspace, TMPDIR, CARGO_HOME), and HOM-57 was a large job
      # filling a per-slot 20 GiB /var that the class said nothing about.
      slotClasses = {
        std = {
          overlayGiB = 100;
          varGiB = 20;
          # Disk swap behind zram, on the overlay volume (swapfile below).
          swapGiB = 8;
          runnerMinutes = 180;
          netMBps = 20;
        };
        large = {
          overlayGiB = 150;
          # HOM-57: a check-template round trip's target/ needs 25-35 GiB.
          varGiB = 60;
          swapGiB = 16;
          runnerMinutes = 360;
          netMBps = 30;
        };
        # Workstation slot (phalanx): same image, swap, timeout and tap-shaping
        # caps as large, but buffered btrfs images without a host io.max cap.
        workstation = {
          overlayGiB = 150;
          varGiB = 60;
          swapGiB = 16;
          runnerMinutes = 360;
          netMBps = 30;
        };
      };
      tc = lib.getExe' pkgs.iproute2 "tc";
      # `ci-shape-tap <tap> <MB/s>`, root, from the slot's tap-up before every
      # boot: tbf (with fq_codel, so DNS and API calls don't queue behind NAR
      # streams) on the tap's egress caps downloads; a police on its ingress
      # caps uploads, enforced by the host, not the guest. The qdiscs go with
      # the tap: no unit, no iptables/nft rule, no extra link (Calico, the
      # guard and the SNAT units never see them).
      shapeTap = pkgs.writeShellScript "ci-shape-tap" ''
        set -euo pipefail
        dev=$1 mbps=$2
        rate=$((mbps * 8))mbit
        # tbf queues: 10 ms of traffic, at least 64 KiB so a GSO frame fits.
        burst=$((mbps * 10000))
        ((burst >= 65536)) || burst=65536
        # A police drops instead, and on a LAN-short RTT each drop stalls TCP
        # for an RTO: with 10 ms of burst a 30 MB/s police passed 1.6 MB/s,
        # with 100 ms 14, with 250 ms 29.6 (veth, iperf3, 2026-11-30).
        police_burst=$((mbps * 250000))
        ${tc} qdisc replace dev "$dev" root handle 1: tbf rate "$rate" burst "$burst" latency 50ms
        ${tc} qdisc replace dev "$dev" parent 1:1 handle 10: fq_codel
        ${tc} qdisc del dev "$dev" ingress 2>/dev/null || true
        ${tc} qdisc add dev "$dev" handle ffff: ingress
        ${tc} filter add dev "$dev" parent ffff: protocol all prio 1 matchall \
          action police rate "$rate" burst "$police_burst" mtu 64kb conform-exceed drop/ok
      '';
      # `ci-shape-check <tap> <MB/s>`: the VM's root preflight refuses to boot
      # unless both limits are on the tap at the class rate.
      shapeCheck = pkgs.writeShellScript "ci-shape-check" ''
        set -euo pipefail
        dev=$1 mbps=$2
        want=$((mbps * 1000000))
        # tc's JSON leaves the police rate out (iproute2 7.3), so read the
        # text token and convert it: tc scales to K/M/G/T only while the value
        # divides exactly, so "240Mbit" and "1Gbit" are exact.
        police_bytes() {
          ${tc} filter show dev "$dev" ingress |
            ${lib.getExe pkgs.gawk} '
              $0 ~ / police / {
                for (i = 1; i < NF; i++) if ($i == "rate") {
                  r = $(i + 1)
                  m = 1
                  if (r ~ /Tbit$/) m = 1e12; else if (r ~ /Gbit$/) m = 1e9
                  else if (r ~ /Mbit$/) m = 1e6; else if (r ~ /Kbit$/) m = 1e3
                  else if (r !~ /^[0-9.]+bit$/) exit 1
                  sub(/[KMGT]?bit$/, "", r)
                  printf "%.0f\n", r * m / 8
                  exit 0
                }
              }'
        }
        if ! ${tc} -j qdisc show dev "$dev" |
          ${lib.getExe pkgs.jq} -e --argjson rate "$want" \
            'any(.[]; .root == true and .kind == "tbf" and .options.rate == $rate)
             and any(.[]; .kind == "ingress")' >/dev/null ||
          [[ $(police_bytes || true) != "$want" ]]; then
          echo "traffic shaping missing on $dev (want $mbps MB/s both ways)" >&2
          exit 1
        fi
      '';
      # `ci-io-check <dir> <slice> <MB/s>`: the VM's root preflight refuses to
      # boot unless the slice's io.max caps writes to the whole disk holding
      # <dir> (the slot images) at the class rate. systemd resolves
      # IOWriteBandwidthMax's path itself (btrfs and partitions included) when
      # it realizes the slice; this computes the disk independently, so a
      # path resolved while /mnt/storage was not mounted, or not at all, fails.
      # On dm/LVM, PKNAME is the dm's backing partition, not the disk systemd
      # picks, so the check would refuse: fail-closed, and no node has dm.
      ioCheck = pkgs.writeShellScript "ci-io-check" ''
        set -euo pipefail
        export PATH=${
          lib.makeBinPath [
            pkgs.util-linux
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.systemd
          ]
        }
        dir=$1 slice=$2 mbps=$3
        fail() {
          echo "slot write limit: $1 (want $mbps MB/s on the disk under $dir)" >&2
          exit 1
        }
        source=$(findmnt -no SOURCE -T "$dir") || fail "no mount for $dir"
        part=''${source%%\[*}
        [[ -b $part ]] || fail "$dir is on $source, not a block device"
        disk=$(lsblk -no PKNAME "$part" | head -n 1)
        [[ -n $disk ]] || disk=$(basename "$(realpath "$part")")
        devno=$(<"/sys/class/block/$disk/dev") || fail "no device number for $disk"
        cgroup=$(systemctl show -P ControlGroup "$slice")
        [[ -n $cgroup ]] || fail "$slice is not realized"
        grep -qxE "$devno( [a-z]+=[0-9a-z]+)* wbps=$((mbps * 1000000))( [a-z]+=[0-9a-z]+)*" \
          "/sys/fs/cgroup$cgroup/io.max" || fail "io.max of $slice has no wbps for $disk ($devno)"
      '';
      pickupSeconds = 5 * 60;
      reportingMarginMinutes = 5;
      untrustedLimitSeconds = 90 * 60;
      # Slot-host fail-safe starts at boot submission, not observed pickup.
      expiryBootMarginMinutes = 5;
      expiryMinutes = (untrustedLimitSeconds + pickupSeconds) / 60 + expiryBootMarginMinutes;
      vmStartSeconds = 90;
      vmStopSeconds = 30;
      classFor =
        spec:
        let
          class = slotClasses.${spec.class} or (throw "forgejoEphemeral: unknown slot class ${spec.class}.");
          guestMinutes = class.runnerMinutes + pickupSeconds / 60 + reportingMarginMinutes;
        in
        class
        // {
          inherit guestMinutes;
          hostMinutes = guestMinutes + 5;
        };
      # The bare-metal cluster nodes (_ci-slots.nix `nodes`), with Calico and
      # kube-proxy rules in filter/nat and RKE2's memory reservation.
      nodeHost = builtins.hasAttr hostName (args.ciNodes or self.lib.ciNodes);
      hostUseNetworkd = config.networking.useNetworkd;
      usesDummySnat = hosted && (host.egress.interface or null) != null;
      snatUnit = "forgejo-ephemeral-snat.service";
      snatAddresses = builtins.filter (address: address != null) [
        cfg.egressAddress
        cfg.egressTrustedAddress
      ];
      # Standalone dummy SNAT service for non-node hosts that declare
      # egress.interface (e.g. phalanx); nodes keep their own definition in
      # modules/taghmata/node.nix so existing node units remain byte-identical.
      standaloneSnatServices =
        let
          inherit (host) uplink;
          inherit (host.egress) interface;
          ip = lib.getExe' pkgs.iproute2 "ip";
          arping = lib.getExe' pkgs.iputils "arping";
          nft = lib.getExe pkgs.nftables;
          dropArpTable = "add table arp ${nodeArpTable}; delete table arp ${nodeArpTable}";
          arpRules = ''
            add table arp ${nodeArpTable}
            delete table arp ${nodeArpTable}
            table arp ${nodeArpTable} {
              chain output {
                type filter hook output priority filter; policy accept;
                arp saddr ip { ${lib.concatStringsSep ", " snatAddresses} } oifname != "${uplink}" counter drop
              }
            }
          '';
          uplinkDevice = "sys-subsystem-net-devices-${uplink}.device";
        in
        lib.optionalAttrs (usesDummySnat && !nodeHost) {
          forgejo-ephemeral-snat = {
            description = "Claim the CI SNAT addresses on ${interface}";
            wantedBy = [ "multi-user.target" ];
            wants = [ "network-online.target" ];
            bindsTo = [ uplinkDevice ];
            after = [
              "network-online.target"
              uplinkDevice
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              Restart = "on-failure";
              RestartSec = 10;
              OOMScoreAdjust = 1000;
            };
            script = ''
              set -eu
              for _ in $(seq 60); do
                [[ -n $(${ip} -4 -o address show dev ${uplink} scope global) ]] && break
                sleep 1
              done
              if [[ -z $(${ip} -4 -o address show dev ${uplink} scope global) ]]; then
                echo "CI SNAT: ${uplink} has no IPv4 address after 60 s" >&2
                exit 1
              fi
              for dev in all ${uplink}; do
                for key in arp_ignore arp_filter; do
                  if [[ $(<"/proc/sys/net/ipv4/conf/$dev/$key") != 0 ]]; then
                    echo "CI SNAT needs $key=0 on $dev to answer LAN ARP for the dummy addresses" >&2
                    exit 1
                  fi
                done
              done
              for address in ${lib.escapeShellArgs snatAddresses}; do
                if ! ${addressProbe} ${uplink} "$address"; then
                  echo "CI SNAT refused: ARP duplicate-address probe for $address on ${uplink} failed" >&2
                  exit 1
                fi
              done
              ${ip} link delete ${interface} 2>/dev/null || true
              unclaim() {
                ${ip} link delete ${interface} 2>/dev/null || true
                ${nft} ${lib.escapeShellArg dropArpTable}
              }
              trap unclaim EXIT
              ${nft} -f - <<'NFT'
              ${arpRules}NFT
              ${ip} link add ${interface} type dummy
              ${ip} link set ${interface} up
              for address in ${lib.escapeShellArgs snatAddresses}; do
                ${ip} -4 address add "$address/32" dev ${interface}
              done
              for address in ${lib.escapeShellArgs snatAddresses}; do
                ${arping} -q -U -c 2 -I ${uplink} "$address"
                echo "CI SNAT: announced $address on ${uplink} (gratuitous ARP)"
              done
              trap - EXIT
            '';
            preStop = ''
              if ${ip} link show dev ${interface} >/dev/null 2>&1; then
                ${ip} link delete ${interface}
              fi
              ${nft} ${lib.escapeShellArg dropArpTable}
            '';
          };
        }
        // lib.optionalAttrs (usesDummySnat && (host.allowOffline or false)) {
          forgejo-ephemeral-snat-resume = {
            description = "Re-announce CI SNAT addresses on ${uplink} after system resume";
            wantedBy = [ "post-resume.target" ];
            after = [
              "post-resume.target"
              snatUnit
            ];
            requires = [ snatUnit ];
            serviceConfig = {
              Type = "oneshot";
              OOMScoreAdjust = 1000;
            };
            script = ''
              set -eu
              for _ in $(seq 30); do
                [[ -n $(${ip} -4 -o address show dev ${uplink} scope global) ]] && break
                sleep 1
              done
              if [[ -z $(${ip} -4 -o address show dev ${uplink} scope global) ]]; then
                echo "CI SNAT resume: ${uplink} has no IPv4 address after 30 s" >&2
                exit 0
              fi
              for address in ${lib.escapeShellArgs snatAddresses}; do
                if [[ -n $(${ip} -4 -o address show dev ${interface} to "$address/32") ]]; then
                  ${arping} -q -U -c 2 -I ${uplink} "$address"
                  echo "CI SNAT resume: re-announced $address on ${uplink} (gratuitous ARP)"
                fi
              done
            '';
          };
        };
      mkSlot =
        slot: declared:
        let
          nodeSlot = nodeHost;
          # The guest is the node's CI memory, which kubelet's system-reserved
          # already holds back (nodeMemory, taghmata/node.nix); asserted below.
          reservedMemory = cfg.nodeMemory;
          spec = declared // lib.optionalAttrs nodeSlot { memory = declared.memory or reservedMemory; };
          # The cap protects the shared SN700 (Longhorn/CNPG, Garage, swap).
          # etcd is on a separate NVMe; WAL fsync p99 did not rise during
          # capped writes. O_DIRECT removed the buffered-write host CPU cost,
          # but SN700 co-tenant latency above 40 MB/s is unmeasured. Ryza keeps
          # buffered btrfs uncapped to avoid shared writeback and reclaim stalls.
          nodeWriteMBps = spec.nodeWriteMBps or 40;
          guestDirtyLimits = spec.guestDirtyLimits or null;
          workstationSlot = spec.class == "workstation";
          # Per-trait flags: node slots carry ext4 O_DIRECT, io.max write cap,
          # and mangle guards for RKE2/Calico; workstation slots share the
          # dummy SNAT interface, 100 GiB host free-space floor, and OOM/high
          # memory protection without O_DIRECT, io.max, or mangle chains.
          directIO = nodeSlot;
          ioLimit = nodeSlot;
          mangleGuard = nodeSlot;
          protectSlot = nodeSlot || workstationSlot || (fleet.protectStdSlots or false);
          slotOOM = lib.optionalAttrs protectSlot { OOMScoreAdjust = 1000; };
          hostFloorGiB = if nodeSlot || workstationSlot then 100 else 0;
          allowOffline = host.allowOffline or false;
          pauseFile = host.pauseFile or null;
          inhibitUnit = "forgejo-ephemeral-sleep-inhibit@${slot}";
          class = classFor spec;
          # Keep index 1's names. Later slices are siblings, not children of
          # forgejo-ephemeral.slice (which has its own quota).
          suffix = lib.optionalString (spec.index != 1) "-${toString spec.index}";
          slotUser = "microvm-eph${suffix}";
          sliceName = "forgejo-ephemeral${lib.optionalString (spec.index != 1) (toString spec.index)}";
          slice = "${sliceName}.slice";
          vm = "microvm@${slot}";
          installer = "install-microvm-${slot}";
          # Root-only writes to current/booted and the virtiofsd working directory.
          # QEMU owns only its runtime data, never the parent used by root hooks.
          controlDir = "${config.microvm.stateDir}/${slot}";
          vmDir = "${controlDir}/job";
          credentials = slotCredentials slot;
          credDir = "${credentials}/${slot}";
          credIds = [
            "runner-token"
            "runner-uuid"
            "job-handle"
          ]
          ++ lib.optionals (!fixedPilot) [
            "forgejo-url"
            "runner-label"
          ]
          ++ lib.optional sccacheRoSlot "sccache-ro-credentials";
          # Root-only host dir behind a second virtiofs share (HOM-31).
          trustDir = "${credentials}/${slot}-trust";
          overlay = "/nix/.rw-store";
          images = [
            "nix-store-overlay.img"
            "var.img"
          ];
          # The link to the guest, numbered by the slot's index (_ci-slots.nix).
          tap = "vm-eph-${toString spec.index}";
          inherit (host) uplink;
          # Ryza binds on the uplink; the nodes answer for a separate dummy.
          addressInterface = host.egress.interface or uplink;
          mac = "02:00:00:c1:00:${
            lib.fixedWidthString 2 "0" (lib.toLower (lib.toHexString (spec.index + 2)))
          }";
          subnet = "10.99.${toString (spec.index + 1)}";
          gateway = "${subnet}.1";
          address = "${subnet}.2";
          egress = cfg.egressAddress;
          trustedEgress = cfg.egressTrustedAddress;
          egressUnit = egressUnitFor slot;
          cleanupUnit = egressCleanupFor slot;
          persistentPaths = inaccessibleVMs slot;
          guard = "forgejo-ephemeral-firewall${suffix}";
          outChain = "${hostName}-eph-out${suffix}";
          inChain = "${hostName}-eph-in${suffix}";
          dependencies = [
            "${installer}.service"
            "${guard}.service"
          ];
          nonPublic = [
            "0.0.0.0/8"
            "10.0.0.0/8"
            "100.64.0.0/10"
            "127.0.0.0/8"
            "169.254.0.0/16"
            "172.16.0.0/12"
            "192.0.0.0/24"
            "192.0.2.0/24"
            "192.88.99.0/24"
            "192.168.0.0/16"
            "198.18.0.0/15"
            "198.51.100.0/24"
            "203.0.113.0/24"
            "224.0.0.0/3"
          ];
          # Install outside the stock firewall/NAT chains. Their reload flushes
          # those chains non-atomically; this tap's restrictions must stay in force.
          guardChainTable =
            if mangleGuard then
              ''"$cmd" = iptables && "$table" != nat''
            else
              ''"$cmd/$table" = iptables/filter'';
          guardScript = ''
            set -eu -o pipefail
            apply() {
              local cmd="$1" table="$2" hook
              shift 2
              local -a hooks=( "$@" ) words
              {
                printf '*%s\n' "$table"
                if [[ "$action" = start && ${guardChainTable} ]]; then
                  printf ':%s - [0:0]\n' ${outChain} ${inChain}
                  cat <<'RULES'
            -F ${outChain}
            -F ${inChain}
            -A ${outChain} ! -s ${address} -j DROP
            -A ${outChain} ! -o ${uplink} -j DROP
            -A ${outChain} -m conntrack --ctstate INVALID -j DROP${lib.optionalString mangleGuard "\n-A ${outChain} -m conntrack --ctstate DNAT -j DROP"}
            -A ${outChain} -d ${guardAddress} -p udp --dport 53 -j ACCEPT
            -A ${outChain} -d ${guardAddress} -p tcp --dport 53 -j ACCEPT
            -A ${outChain} -d ${guardAddress} -p tcp --dport 443 -j ACCEPT
            ${lib.concatMapStringsSep "\n" (net: "-A ${outChain} -d ${net} -j DROP") nonPublic}
            -A ${outChain} -p tcp --dport 443 -j ACCEPT
            -A ${outChain} -j DROP
            -A ${inChain} -i ${uplink} -d ${address} -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
            -A ${inChain} -j DROP
            RULES
                fi
                for hook in "''${hooks[@]}"; do
                  read -r -a words <<< "$hook"
                  if "$cmd" -w -t "$table" -C "''${words[@]}" 2>/dev/null; then
                    printf -- '-D %s\n' "$hook"
                  fi
                  if [[ "$action" = start ]]; then
                    printf -- '-I %s\n' "$hook"
                  fi
                done
                if [[ "$action" = stop && ${guardChainTable} ]]; then
                  for chain in ${outChain} ${inChain}; do
                    if iptables -w ${lib.optionalString mangleGuard ''-t "$table" ''}-S "$chain" >/dev/null 2>&1; then
                      printf -- '-F %s\n-X %s\n' "$chain" "$chain"
                    fi
                  done
                fi
                printf 'COMMIT\n'
              } | "$cmd-restore" --wait --noflush
            }
            apply_rules() {
              local action="$1"
              ${lib.optionalString mangleGuard ''
                # mangle INPUT/FORWARD run after PREROUTING DNAT but before
                # filter. A later filter ACCEPT from Calico cannot undo a drop.
                apply iptables mangle 'INPUT -i ${tap} -j DROP' 'OUTPUT -o ${tap} -j DROP' \
                  'FORWARD -i ${tap} -j ${outChain}' 'FORWARD -o ${tap} -j ${inChain}'
                apply ip6tables mangle 'INPUT -i ${tap} -j DROP' 'OUTPUT -o ${tap} -j DROP' \
                  'FORWARD -i ${tap} -j DROP' 'FORWARD -o ${tap} -j DROP'
              ''}apply iptables nat 'POSTROUTING -s ${address}/32 -o ${uplink} -j SNAT --to-source ${egress}'
              apply ip6tables filter 'INPUT -i ${tap} -j DROP' 'OUTPUT -o ${tap} -j DROP' \
                'FORWARD -i ${tap} -j DROP' 'FORWARD -o ${tap} -j DROP'
              apply iptables filter 'INPUT -i ${tap} -j DROP' 'OUTPUT -o ${tap} -j DROP' \
                'FORWARD -i ${tap} -j ${outChain}' 'FORWARD -o ${tap} -j ${inChain}'
            }
          '';
          # Node slots only: refuse to boot unless the slice's io.max caps the
          # image disk at nodeWriteMBps.
          ioPreflight = pkgs.writeShellScript "${slot}-io-preflight" ''
            ${ioCheck} ${config.microvm.stateDir} ${slice} ${toString nodeWriteMBps} || {
              echo "slot ${slot}: refusing to boot without the ${toString nodeWriteMBps} MB/s write limit on its image disk" >&2
              exit 1
            }
          '';
          # tap-up (microvm-tap-interfaces@, required by the VM) set the limits;
          # refuse to boot if they are not on the tap.
          shapePreflight = pkgs.writeShellScript "${slot}-shape-preflight" ''
            ${shapeCheck} ${tap} ${toString class.netMBps} || {
              echo "slot ${slot}: refusing to boot without the ${toString class.netMBps} MB/s limits on ${tap}" >&2
              exit 1
            }
          '';
          egressAddressPreflight = pkgs.writeShellScript "${slot}-egress-address-preflight" ''
            set -eu
            address=$(${lib.getExe' pkgs.iproute2 "ip"} -4 -o address show dev ${addressInterface} to ${egress}/32)
            if [[ -z "$address" ]] || ! ${addressProbe} ${uplink} ${egress}; then
              echo "slot ${slot}: untrusted SNAT address ${egress} missing from ${addressInterface} or failed duplicate-address probe on ${uplink}" >&2
              exit 1
            fi
            # forgejo-ephemeral-snat's ARP table (taghmata/node.nix) keeps the
            # node's other NICs from answering for the SNAT /32s. Without it the
            # router can send the slot's replies to enp2s0, where they're dropped.
            if ! table=$(${lib.getExe pkgs.nftables} list table arp ${nodeArpTable} 2>&1) || [[ "$table" != *" ${egress},"* && "$table" != *" ${egress} "* ]]; then
              echo "slot ${slot}: ARP table 'arp ${nodeArpTable}' for ${egress} is missing; restart forgejo-ephemeral-snat before starting a slot" >&2
              exit 1
            fi
          '';
          # Trusted egress (docs/manual.md "Trusted slot egress"): only HTTPS to the guard
          # leaves from the second source, above the guard's default SNAT rule.
          # The filter chains are unchanged. Exit codes 10 and 11 are slotctl's
          # egress-address-conflict and egress-address-missing refusals.
          # Fail closed: the VM preflight checks the NAT table and conntrack
          # itself, so isolation never depends on ExecStop having worked.
          egressRule = "POSTROUTING -s ${address}/32 -d ${guardAddress}/32 -p tcp --dport 443 -o ${uplink} -j SNAT --to-source ${trustedEgress}";
          # Any form of a trusted SNAT rule for this slot, as `iptables -S` prints it.
          egressPattern = "^-A POSTROUTING .*-s ${lib.escapeRegex address}/32( |$).*--to-source ${lib.escapeRegex trustedEgress}([ :-]|$)";
          egressCommon = ''
            set -u -o pipefail
            iptables=${lib.getExe' config.networking.firewall.package "iptables"}
            conntrack=${lib.getExe' pkgs.conntrack-tools "conntrack"}
            ip=${lib.getExe' pkgs.iproute2 "ip"}
            probe=${addressProbe}
            systemctl=${lib.getExe' pkgs.systemd "systemctl"}
            notify=${lib.getExe' pkgs.systemd "systemd-notify"}
            grep=${lib.getExe' pkgs.gnugrep "grep"}
            read -r -a rule <<< ${lib.escapeShellArg egressRule}
            nat() { "$iptables" -w 5 -t nat "$@"; }
            # 0 present, 1 absent. Anything else is an error, never "absent".
            has_rule() {
              local status=0
              nat -C "''${rule[@]}" 2>/dev/null || status=$?
              return "$status"
            }
            listed_rules() {
              local out
              out=$(nat -S POSTROUTING) || return 1
              # grep exits 1 for "no match"; anything else (an error) fails closed.
              printf '%s\n' "$out" | "$grep" -E -- ${lib.escapeShellArg egressPattern} || [[ $? == 1 ]]
            }
            # The exact rule until -C says absent, then any other form -S shows.
            remove_rules() {
              local status lines line words attempt
              for attempt in 1 2 3 4 5 6 7 8; do
                status=0
                has_rule || status=$?
                if (( status == 0 )); then
                  nat -D "''${rule[@]}" || return 1
                  continue
                elif (( status != 1 )); then
                  return 1
                fi
                lines=$(listed_rules) || return 1
                [[ -z "$lines" ]] && return 0
                while read -r line; do
                  read -r -a words <<< "''${line#-A }"
                  nat -D "''${words[@]}" || return 1
                done <<< "$lines"
              done
              return 1
            }
            # Established flows keep their NAT binding: drop the ones NATed to the
            # trusted source. conntrack -D exits 1 when nothing matched; -L decides.
            flush_flows() {
              local flows
              "$conntrack" -D --orig-src ${address} --reply-dst ${trustedEgress} >/dev/null 2>&1 || true
              flows=$("$conntrack" -L --orig-src ${address} --reply-dst ${trustedEgress} 2>/dev/null) || return 1
              [[ -z "$flows" ]]
            }
            clean() {
              remove_rules && flush_flows
            }
            unit_idle() {
              local state job
              state=$("$systemctl" show --property=ActiveState --value ${egressUnit}.service) || return 1
              job=$("$systemctl" show --property=Job --value ${egressUnit}.service) || return 1
              [[ "$state" == inactive && -z "$job" ]]
            }
            present() {
              [[ -n "$("$ip" -4 -o address show dev ${addressInterface} to ${trustedEgress}/32)" ]]
            }
          '';
          # Type=notify: ready once the rule is in, then it lives only as long as
          # the address does. If networkd drops it (a conflict after binding), the
          # unit ends, ExecStop removes the rule and the run is back on the
          # untrusted source instead of sending its forge traffic to a stranger.
          egressStart = pkgs.writeShellScript "${slot}-trusted-egress-start" ''
            ${egressCommon}
            # Watch first, so a removal right after the check below is still seen.
            coproc monitor { exec "$ip" -o -4 monitor address dev ${addressInterface}; }
            watch=''${monitor[0]}
            # networkd probes before it (re)adds the /32 (DuplicateAddressDetection)
            # and drops it on a conflict, so a missing address means don't use it.
            if ! present; then
              echo "trusted egress refused for ${slot}: ${trustedEgress} is not on ${addressInterface}${
                lib.optionalString (!usesDummySnat) "; networkd drops it on an address conflict"
              }" >&2
              exit 11
            fi
            # Probe again before every use: never take an address another host answers for.
            status=0
            "$probe" ${uplink} ${trustedEgress} || status=$?
            if (( status == 1 )); then
              echo "trusted egress refused for ${slot}: another host answers ARP for ${trustedEgress} on ${uplink}; not taking the address" >&2
              exit 10
            elif (( status != 0 )); then
              echo "trusted egress refused for ${slot}: duplicate address probe for ${trustedEgress} failed (arping exit $status)" >&2
              exit 1
            fi
            if ! remove_rules || ! nat -I POSTROUTING 1 "''${rule[@]:1}"; then
              echo "trusted egress refused for ${slot}: cannot install the NAT rule" >&2
              exit 1
            fi
            "$notify" --ready
            echo "trusted egress for ${slot} via ${trustedEgress}"
            while :; do
              if read -r -t 5 line <&"$watch"; then
                [[ "$line" == Deleted* && "$line" == *" inet ${trustedEgress}/32 "* ]] || continue
              else
                # A timeout re-checks the address; a monitor that ended ends the unit.
                status=$?
                if (( status > 128 )) && present; then
                  continue
                fi
              fi
              echo "trusted egress for ${slot} ends: ${trustedEgress} left ${addressInterface}; back to the untrusted source" >&2
              exit 0
            done
          '';
          # The guard's reload re-inserts its own rule first; go back above it.
          egressReload = pkgs.writeShellScript "${slot}-trusted-egress-reload" ''
            ${egressCommon}
            remove_rules && nat -I POSTROUTING 1 "''${rule[@]:1}"
          '';
          # ExecStop and ExecStopPost (the latter also after a failed stop).
          egressStop = pkgs.writeShellScript "${slot}-trusted-egress-stop" ''
            ${egressCommon}
            if ! clean; then
              echo "trusted egress for ${slot}: cannot remove the NAT rule or flows via ${trustedEgress}" >&2
              exit 1
            fi
          '';
          # Started by slotctl withdraw and scrub. Stops the unit, removes what a
          # failed stop left, clears the failed state, and succeeds only when the
          # unit is idle and no rule or flow is left.
          egressCleanup = pkgs.writeShellScript "${slot}-trusted-egress-cleanup" ''
            ${egressCommon}
            "$systemctl" stop ${egressUnit}.service || true
            if ! clean; then
              echo "trusted egress cleanup for ${slot}: NAT rule or flows via ${trustedEgress} remain; the slot stays unusable" >&2
              exit 1
            fi
            "$systemctl" reset-failed ${egressUnit}.service 2>/dev/null || true
            if ! unit_idle; then
              echo "trusted egress cleanup for ${slot}: ${egressUnit} is not inactive" >&2
              exit 1
            fi
          '';
          # Root, before every boot: the egress unit inactive (not failed, nothing
          # queued: binding to the VM, a stray start would pull the VM up), no
          # trusted rule for this slot and no flow mapped to the trusted source.
          egressPreflight = pkgs.writeShellScript "${slot}-trusted-egress-preflight" ''
            ${egressCommon}
            refuse() {
              echo "refusing to boot ${slot}: $1; run slotctl scrub (or start ${cleanupUnit})" >&2
              exit 1
            }
            unit_idle || refuse "${egressUnit} is not inactive"
            status=0
            has_rule || status=$?
            (( status == 1 )) || refuse "trusted NAT rule present or unreadable (iptables -C exit $status)"
            lines=$(listed_rules) || refuse "cannot list the NAT table"
            [[ -z "$lines" ]] || refuse "a trusted NAT rule for ${address} is present"
            flows=$("$conntrack" -L --orig-src ${address} --reply-dst ${trustedEgress} 2>/dev/null) || refuse "cannot list conntrack"
            [[ -z "$flows" ]] || refuse "flows from ${address} via ${trustedEgress} remain"
          '';
          # Every directory a slot unit names as a mandatory namespace path, in
          # creation order (parents first). The eval check
          # (_forgejo-ephemeral-jobdir-test.nix) reads this list.
          slotDirs = [
            {
              path = controlDir;
              owner = "root";
              group = slotUser;
              mode = "0750";
            }
            {
              path = vmDir;
              owner = slotUser;
              group = slotUser;
              mode = "0700";
            }
            {
              path = credParent;
              owner = "root";
              group = "root";
              mode = "0755";
            }
          ]
          ++ lib.optional (credentials != credParent) {
            path = credentials;
            owner = "root";
            group = "root";
            mode = "0755";
          };
          installLine =
            dir:
            ''"$install" -d -o ${dir.owner} -g ${dir.group} -m ${dir.mode} -- ${lib.escapeShellArg dir.path}'';
          # Refuses a pre-existing symlink. This is a check, not a race-free guard:
          # it relies on the writers of the microvm-owned state dir being trusted.
          prepareDirs = pkgs.writeShellScript "${slot}-prepare-dirs" ''
            set -eu
            for dir in ${lib.escapeShellArgs (map (dir: dir.path) slotDirs)}; do
              if [[ -L "$dir" ]]; then
                printf 'Refusing pre-existing symlink for slot directory: %s\n' "$dir" >&2
                exit 1
              fi
            done
            install=${lib.getExe' pkgs.coreutils "install"}
            ${lib.concatMapStringsSep "\n" installLine slotDirs}
          '';
          slotctlEntry = {
            vm_dir = vmDir;
            credential_dir = credDir;
            # Cleanup still needs this path when delivery is disabled.
            trust_dir = trustDir;
            deliver = cfg.trustedJobs.enable;
            fixed_pilot = fixedPilot;
            user = slotUser;
            group = slotUser;
            # A node's /mnt/storage (Garage + swap) and a workstation's shared
            # btrfs pool keep an extra 100 GiB free headroom above the slot images.
            min_free_bytes = (class.overlayGiB + class.varGiB + 10 + hostFloorGiB) * 1024 * 1024 * 1024;
            expiry_minutes = expiryMinutes;
          }
          # Only with a second source: `egress trusted` and its cleanup in withdraw/scrub.
          // lib.optionalAttrs (trustedEgress != null) { trusted_egress = true; }
          # Only with the RO sccache gate: `stage` accepts 5 or 6 fields and writes sccache-ro-credentials.
          // lib.optionalAttrs sccacheRoSlot { sccache_ro = true; }
          # Only when the slot host defines a local pause file (workstation pause switch).
          // lib.optionalAttrs (pauseFile != null) { pause_file = pauseFile; };
          preflight = pkgs.writeShellScript "${slot}-preflight" ''
            set -eu
            # WorkingDirectory is optional so privileged stop hooks can clean a failed start.
            [[ . -ef ${lib.escapeShellArg vmDir} ]]
            for file in ${lib.escapeShellArgs (map (id: "${credDir}/${id}") credIds)}; do
              [[ -f "$file" && ! -L "$file" && -r "$file" && -s "$file" ]]
            done
            for file in ${lib.escapeShellArgs images}; do
              [[ ! -e "$file" && ! -L "$file" ]]
            done
          '';
          scrub = pkgs.writeShellScript "${slot}-scrub" ''
            set -eu
            if [[ ! -L ${lib.escapeShellArg controlDir} && ! -L ${lib.escapeShellArg vmDir} ]]; then
              ${lib.getExe' pkgs.coreutils "rm"} -f -- ${
                lib.escapeShellArgs (map (image: "${vmDir}/${image}") images)
              }
            fi
            if [[ ! -L ${credParent}${
              lib.optionalString (credentials != credParent) " && ! -L ${credentials}"
            } && -d ${credDir} && ! -L ${credDir} ]]; then
              ${lib.getExe' pkgs.coreutils "rm"} -f -- ${
                lib.escapeShellArgs (map (id: "${credDir}/${id}") credIds)
              }
              # Even '+' commands get the unit's ReadWritePaths bind mounts, so a
              # listed directory is a mount point here (EBUSY). The slot no longer
              # lists credDir; if rmdir still fails, the dispatcher's scrub removes
              # it or reports unexpected files. Never fail the stop path on this.
              ${lib.getExe' pkgs.coreutils "rmdir"} -- ${credDir} \
                || printf 'Leaving %s for the dispatcher scrub\n' ${credDir} >&2
            fi
          '';
          guest =
            {
              config,
              pkgs,
              ...
            }:
            let
              stateDir = "/var/lib/forgejo-one-job";
              sccache = import ./_forgejo-ephemeral-sccache.nix {
                inherit lib pkgs;
                roCredentialsFile =
                  if sccacheRoSlot then "/run/credentials/forgejo-one-job.service/sccache-ro-credentials" else null;
              };
              pickupRunner = pkgs.forgejo-runner.overrideAttrs (old: {
                patches = (old.patches or [ ]) ++ [ ./_forgejo-runner-wait-timeout.patch ];
              });
              urlArg = if fixedPilot then "https://${forgeHosts.ugalabugala}" else ''"$url"'';
              labelArg = if fixedPilot then "nix-eph:host" else ''"$label:host"'';
              checkCredentials =
                if fixedPilot then
                  ''test -n "$uuid" && test -n "$handle" && test -s "$CREDENTIALS_DIRECTORY/runner-token"''
                else
                  ''
                    url=$(cat "$CREDENTIALS_DIRECTORY/forgejo-url")
                    label=$(cat "$CREDENTIALS_DIRECTORY/runner-label")
                    [[ -n "$uuid" && -n "$handle" && -n "$url" && -n "$label" && -s "$CREDENTIALS_DIRECTORY/runner-token" ]]'';
              runnerConfig = (pkgs.formats.yaml { }).generate "forgejo-one-job.yml" {
                runner = {
                  capacity = 1;
                  timeout = "${toString class.runnerMinutes}m";
                  envs = {
                    TMPDIR = "${stateDir}/tmp";
                    CARGO_HOME = "${stateDir}/cargo";
                    CARGO_BUILD_JOBS = toString spec.vcpu;
                  }
                  // lib.optionalAttrs sccacheSlot {
                    RUSTC_WRAPPER = lib.getExe sccache.wrapper;
                    SCCACHE_BUCKET = sccacheCiKey.bucket;
                    SCCACHE_ENDPOINT = "https://${s3Host}";
                    SCCACHE_REGION = sccacheCiKey.region;
                    SCCACHE_S3_ENABLE_VIRTUAL_HOST_STYLE = "false";
                    SCCACHE_IGNORE_SERVER_IO_ERROR = "1";
                  };
                };
                cache.enabled = false;
                host.workdir_parent = "${stateDir}/work";
              };
            in
            {
              imports = lib.optional sccacheSlot sccache.guest;
              networking = {
                hostName = slot;
                useNetworkd = true;
                useDHCP = false;
                enableIPv6 = false;
                # Untrusted sources get the guard's 403 for the trusted-only names.
                hosts.${guardAddress} = [
                  forgeHosts.ugalabugala
                  cacheHost
                ]
                ++ lib.optional (!fixedPilot) forgeHosts.noosphere
                ++ lib.optionals (trustedEgress != null) trustedEgressHosts;
              };
              systemd.network.networks."10-uplink" = {
                matchConfig.MACAddress = mac;
                address = [ "${address}/24" ];
                gateway = [ "${gateway}" ];
                dns = [ guardAddress ];
                networkConfig.IPv6AcceptRA = false;
              };
              # Compressed swap in the guest's own RAM. Evaluating a large NixOS
              # closure needs more than the slot has: on 2026-11-29 `nix` was
              # OOM-killed at about 2.5 GB resident while evaluating enginseer in
              # luna's 3 GiB guest (HOM-32 PR 13 canary). Evaluator heap compresses
              # well, and zram needs no disk, no host change and nothing from the
              # node, whose own memory and kubelet reservation stay as they are.
              zramSwap = {
                enable = true;
                algorithm = "zstd";
                memoryPercent = 100;
              };
              # zram is cheap to page to, so prefer it over dropping file pages.
              boot.kernel.sysctl = {
                "vm.swappiness" = 180;
              }
              // lib.optionalAttrs (guestDirtyLimits != null) {
                "vm.dirty_background_bytes" = guestDirtyLimits.backgroundBytes;
                "vm.dirty_bytes" = guestDirtyLimits.bytes;
              };
              # Disk swap behind zram, for the rest. zram alone was not enough:
              # on the second luna run (2026-11-29) `nix` evaluated enginseer for
              # 28 minutes and was OOM-killed again with zram full. The old host
              # runner had the same 3 GiB cgroup but could spill into the node's
              # disk swap; a guest can't. The swapfile sits on the overlay
              # volume, an image on the node's /mnt/storage (the second NVMe,
              # not etcd's), recreated with the volume for every job. Its lower
              # priority keeps zram the first tier (NixOS gives zram priority 5).
              #
              # Not `swapDevices` with `size`: NixOS creates that file with dd,
              # so every boot wrote 16 GiB of zeros (42 s on luna, 2026-11-29)
              # before the job could start, even for jobs that never swap.
              # `fallocate` on the volume's ext4 is instant and writes nothing;
              # swapon accepts its unwritten extents. Best effort: a job still
              # runs, with zram only, if this fails.
              systemd.services.ci-disk-swap = {
                description = "Disk swap behind zram for this job";
                wantedBy = [ "multi-user.target" ];
                before = [ "forgejo-one-job.service" ];
                unitConfig.RequiresMountsFor = [ overlay ];
                path = [ pkgs.util-linux ];
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                };
                script = ''
                  f=${overlay}/swapfile
                  rm -f "$f"
                  fallocate -l ${toString class.swapGiB}G "$f"
                  chmod 0600 "$f"
                  mkswap "$f" >/dev/null
                  swapon --priority 1 "$f"
                '';
                preStop = "swapoff ${overlay}/swapfile || true";
              };
              microvm = {
                hypervisor = "qemu";
                inherit (spec) vcpu;
                mem = spec.memory * 1024;
                balloon = true;
                virtiofsd.group = slotUser;
                # The upstream tap-up script hardcodes user microvm. Match its
                # vnet header and multi-queue flags, but attach this slot's UID.
                binScripts.tap-up = lib.mkForce (
                  ''
                    set -euo pipefail
                    if [ -e /sys/class/net/${tap} ]; then
                      ${lib.getExe' pkgs.iproute2 "ip"} link delete ${tap}
                    fi
                    ${lib.getExe' pkgs.iproute2 "ip"} tuntap add name ${tap} mode tap user ${slotUser} vnet_hdr multi_queue
                  ''
                  + lib.optionalString (!hostUseNetworkd) ''
                    ${lib.getExe' pkgs.iproute2 "ip"} addr replace ${gateway}/24 dev ${tap}
                  ''
                  + ''
                    ${lib.getExe' pkgs.iproute2 "ip"} link set ${tap} up
                    ${shapeTap} ${tap} ${toString class.netMBps}
                  ''
                );
                shares = [
                  {
                    tag = "ro-store";
                    socket = "${controlDir}/${slot}-virtiofs-ro-store.sock";
                    source = "/nix/store";
                    mountPoint = "/nix/.ro-store";
                    proto = "virtiofs";
                    readOnly = true;
                  }
                ];
                writableStoreOverlay = overlay;
                # Node slots open their images with O_DIRECT (cache=none): the
                # write limit (io.max) then throttles QEMU's own submissions,
                # and the host neither copies every guest write into its page
                # cache nor writes it back from uncharged kworkers. Buffered,
                # throttled writeback would pile dirty pages into the slice,
                # which already lives at MemoryHigh. The guest keeps its own
                # cache. Ryza stays buffered: O_DIRECT on btrfs with data
                # checksums can fail checksums when the guest changes a buffer
                # in flight. Node images are on ext4 (asserted).
                volumes = map (volume: volume // { direct = directIO; }) [
                  {
                    image = builtins.elemAt images 0;
                    mountPoint = overlay;
                    size = class.overlayGiB * 1024;
                  }
                  {
                    image = builtins.elemAt images 1;
                    mountPoint = "/var";
                    size = class.varGiB * 1024;
                  }
                ];
                interfaces = [
                  {
                    type = "tap";
                    id = tap;
                    inherit mac;
                  }
                ];
                credentialFiles = lib.genAttrs credIds (id: "${credDir}/${id}");
              };
              nix.settings = {
                experimental-features = [
                  "nix-command"
                  "flakes"
                  # As modules/stc/_base.nix: jobs evaluate omnissiah, which may use `|>`.
                  "pipe-operators"
                ];
                build-dir = "${overlay}/builds";
                substituters = [ "https://${cacheHost}" ];
                # Nix opens 25 by default. Each is a stream in ncps, whose kernel
                # socket memory counts against its 2Gi limit outside GOMEMLIMIT;
                # five cold slots at 25 each OOM-killed it at 1Gi (2026-12-05).
                # Bandwidth, not parallelism, bounds a cold pull.
                http-connections = 16;
                # Substitute even derivations marked allowSubstitutes = false
                # (runCommandLocal, writeText, applyPatches). On a 2-vCPU slot,
                # building them costs more than fetching. The CI profile of
                # 2026-12-07 counted devenv's `devenv-nixpkgs-patched` IFD
                # rebuilt in every job (29-61 s) and ~294 tiny NixOS-test
                # derivations in every ci-vm (~274 s). Trusted master jobs upload
                # them like any other build, so ncps has them.
                always-allow-substitutes = true;
                trusted-public-keys = [
                  (builtins.readFile (self.lib.vars.shared "ncps-signing-key" "ncps-signing-key.pub"))
                ];
                max-jobs = 1;
                cores = spec.vcpu;
                # Collect below a fifth of the overlay free, up to half, as the
                # retired persistent CI guests did.
                min-free = class.overlayGiB / 5 * 1024 * 1024 * 1024;
                max-free = class.overlayGiB / 2 * 1024 * 1024 * 1024;
              };
              users.groups.forgejo-one-job = { };
              users.users.forgejo-one-job = {
                isSystemUser = true;
                group = "forgejo-one-job";
                home = stateDir;
              };
              systemd.coredump.enable = false;
              systemd.services.forgejo-one-job = {
                description = "Run one addressed Forgejo job and power off";
                wantedBy = [ "multi-user.target" ];
                wants = [ "network-online.target" ];
                after = [ "network-online.target" ];
                unitConfig = {
                  RequiresMountsFor = [
                    "/var"
                    overlay
                  ];
                  SuccessAction = "poweroff";
                  FailureAction = "poweroff";
                };
                path = lib.optional sccacheSlot sccache.wrapper ++ [ config.nix.package ] ++ slotToolset pkgs;
                serviceConfig = {
                  Type = "exec";
                  User = "forgejo-one-job";
                  Group = "forgejo-one-job";
                  StateDirectory = "forgejo-one-job";
                  StateDirectoryMode = "0700";
                  WorkingDirectory = stateDir;
                  LoadCredential = credIds;
                  Restart = "no";
                  SuccessExitStatus = [ 2 ]; # Bounded pickup expired without a task.
                  RuntimeMaxSec = "${toString class.guestMinutes}min";
                  TimeoutStopSec = "15s";
                  NoNewPrivileges = true;
                  LimitCORE = 0;
                };
                script = ''
                  set -eu
                  mkdir -p tmp cargo work
                  uuid=$(cat "$CREDENTIALS_DIRECTORY/runner-uuid")
                  handle=$(cat "$CREDENTIALS_DIRECTORY/job-handle")
                  ${checkCredentials}
                  exec ${lib.getExe pickupRunner} --config ${runnerConfig} one-job \
                    --url ${urlArg} --uuid "$uuid" --token-url 'file:$CREDENTIALS_DIRECTORY/runner-token' \
                    --label ${labelArg} --handle "$handle" --wait-timeout ${toString pickupSeconds}s
                '';
              };
            };
          sandbox = {
            # The installer and tmpfiles finish before systemd builds the namespace.
            ReadWritePaths = [
              credentials
              vmDir
            ];
            InaccessiblePaths = persistentPaths;
            CapabilityBoundingSet = slotCapabilities;
          };
          remoteProperties =
            commonSandbox
            // sandbox
            // {
              RestrictAddressFamilies = [ "AF_UNIX" ];
              IPAddressDeny = "any";
              User = "root";
              Group = "root";
              RuntimeMaxSec = "95s";
              TimeoutStopSec = "5s";
              Requires = dependencies;
              After = dependencies ++ [ "systemd-tmpfiles-setup.service" ];
            };
          remoteAction = pkgs.writeShellScript "${slot}-remote-slotctl" ''
            umask 077
            # Refuse overlapping requests before submitting to PID 1. The inner
            # slotctl lock also covers subprocesses if this SSH command disappears.
            ${lib.getExe' pkgs.util-linux "flock"} --nonblock --conflict-exit-code 75 ${lockRoot}/${slot}.request.lock \
              ${lib.getExe' pkgs.systemd "systemd-run"} --system --wait --pipe --quiet --collect \
              --service-type=exec --expand-environment=no \
              ${
                lib.escapeShellArgs (
                  lib.mapAttrsToList (name: value: "--property=${name}=${toString value}") remoteProperties
                )
              } \
              -- ${slotctl} "$@"
            status=$?
            if [[ $status == 75 ]]; then
              printf '%s\n' slot-busy >&2
              exit 1
            fi
            exit "$status"
          '';
        in
        {
          inherit
            spec
            slotDirs
            prepareDirs
            slotctlEntry
            sandbox
            remoteProperties
            remoteAction
            dependencies
            vm
            controlDir
            trustDir
            egressRule
            egressUnit
            cleanupUnit
            egressPattern
            egressStart
            egressReload
            egressStop
            egressCleanup
            egressPreflight
            ;
          inherit (class) runnerMinutes netMBps varGiB;
          inherit tap shapePreflight ioPreflight;
          writeMBps = if ioLimit then nodeWriteMBps else null;
          users.groups.${slotUser} = { };
          users.users.${slotUser} = {
            isSystemUser = true;
            group = slotUser;
            # No kvm group: /dev/kvm, /dev/vhost-net and /dev/net/tun are 0666 on
            # Ryza. Without it the slot can't write the microvm:kvm 0775 state
            # dir or the legacy guests' dirs, even outside its sandbox.
          };
          # Keep the upstream GC link, but the installer creates the directories:
          # tmpfiles refuses the owner transition from the microvm-owned parent.
          systemd.tmpfiles.settings."10-microvm".${controlDir} = lib.mkForce { };
          microvm.vms.${slot} = {
            autostart = false;
            restartIfChanged = false;
            config = {
              imports = [ guest ];
              system.stateVersion = config.system.stateVersion;
              # virtiofsd --readonly enforces this on the host; make the guest
              # mount flag truthful too. Last, so it overrides "defaults" (rw).
              fileSystems."/nix/.ro-store".options = lib.mkAfter [ "ro" ];
            };
          };
          systemd.network.networks."20-${tap}" = {
            matchConfig.Name = tap;
            address = [ "${gateway}/24" ];
            networkConfig = {
              ConfigureWithoutCarrier = true;
              IPv6AcceptRA = false;
              LinkLocalAddressing = "no";
            };
            linkConfig.RequiredForOnline = "no";
          };
          # The guest's vCPUs, and its memory plus one GiB for QEMU and virtiofsd.
          # Protected slots (every node slot; Ryza after `protectStdSlots`) are
          # the first OOM victims (OOMScoreAdjust below): on a node that extra
          # GiB is not reserved. Their MemoryHigh sits 256 MiB under MemoryMax,
          # so it throttles only QEMU/virtiofsd overhead above the guest. At the
          # guest size the touched memfd alone would keep the slice over `high`
          # and every later charge (store reads, image writes) would crawl.
          systemd.slices.${sliceName}.sliceConfig = {
            CPUQuota = "${toString (spec.vcpu * 100)}%";
            MemoryMax = "${toString (spec.memory + 1)}G";
            MemorySwapMax = 0;
            IOWeight = 20;
          }
          // lib.optionalAttrs ioLimit {
            # The write limit on the disk holding the images (io.max works
            # without an IO scheduler, unlike IOWeight). systemd resolves the
            # path to its whole disk; the VM's io preflight checks the result.
            # In bytes, so the limit is nodeWriteMBps exactly.
            IOWriteBandwidthMax = "${config.microvm.stateDir} ${toString (nodeWriteMBps * 1000000)}";
          }
          // lib.optionalAttrs protectSlot {
            MemoryHigh = "${toString (spec.memory * 1024 + 768)}M";
          };
          systemd.services =
            lib.mapAttrs (_: service: service // { serviceConfig = (service.serviceConfig or { }) // slotOOM; })
              (
                {
                  ${installer} = {
                    unitConfig = {
                      RequiresMountsFor = [ config.microvm.stateDir ];
                      # Re-run before every VM, dispatcher and support-unit start, so
                      # repeated manual restarts must not trip start-limit-hit.
                      StartLimitIntervalSec = 0;
                    };
                    serviceConfig = {
                      # Both the installer and its pre-start must be able to start with no slot directory.
                      WorkingDirectory = lib.mkForce "/";
                      ExecStartPre = [ "+${prepareDirs}" ];
                    };
                    script = lib.mkBefore ''
                      cd -- ${lib.escapeShellArg controlDir}
                    '';
                  };
                  ${guard} = {
                    description = "Restrict traffic on the Forgejo one-job tap";
                    after = [ "firewall.service" ] ++ lib.optional usesDummySnat snatUnit;
                    requires = [ "firewall.service" ];
                    bindsTo = lib.optional usesDummySnat snatUnit;
                    path = [
                      config.networking.firewall.package
                      pkgs.coreutils
                    ];
                    reloadIfChanged = true;
                    script = guardScript + "\napply_rules start\n";
                    reload = guardScript + "\napply_rules start\n";
                    preStop = guardScript + "\napply_rules stop\n";
                    serviceConfig = {
                      Type = "oneshot";
                      RemainAfterExit = true;
                    };
                  };
                  ${vm} = {
                    # A oneshot without RemainAfterExit: every start re-runs it.
                    requires = [ "${installer}.service" ];
                    bindsTo = [ "${guard}.service" ];
                    after = [ "${guard}.service" ];
                    serviceConfig = {
                      Slice = slice;
                      User = slotUser;
                      Group = slotUser;
                      # Optional, so namespace setup and chdir cannot fail before the
                      # first ExecStartPre or in the '+' stop hooks; preflight checks it.
                      # QEMU only reads the credentials (fw_cfg), so credDir is not
                      # listed: its bind mount made the scrub's rmdir fail with EBUSY.
                      WorkingDirectory = "-${vmDir}";
                      ProtectSystem = "strict";
                      ReadWritePaths = [ "-${vmDir}" ];
                      ProtectHome = true;
                      PrivateTmp = true;
                      # The pre-created TAP carries frames via /dev/net/tun, not IP sockets.
                      RestrictAddressFamilies = [ "AF_UNIX" ];
                      IPAddressDeny = "any";
                      InaccessiblePaths =
                        persistentPaths
                        ++ lib.optionals workstationSlot [
                          "-/run/secrets"
                          "-/run/secrets.d"
                          "-/var/lib/sops-nix"
                          "-/var/lib/libvirt"
                        ];
                      NoNewPrivileges = true;
                      Restart = "no";
                      RuntimeMaxSec = "${toString class.hostMinutes}min";
                      TimeoutStartSec = "${toString vmStartSeconds}s";
                      TimeoutStopSec = "${toString vmStopSeconds}s";
                      ExecStartPre = [
                        "+${prepareDirs}"
                        preflight
                        "+${shapePreflight}"
                      ]
                      ++ lib.optional ioLimit "+${ioPreflight}"
                      ++ lib.optional usesDummySnat "+${egressAddressPreflight}"
                      ++ lib.optional (trustedEgress != null) "+${egressPreflight}";
                      ExecStopPost = [ "+${scrub}" ];
                      LimitCORE = 0;
                    };
                  }
                  // lib.optionalAttrs allowOffline {
                    wants = [ "${inhibitUnit}.service" ];
                  };
                  "microvm-set-booted@${slot}" = {
                    overrideStrategy = "asDropin";
                    requires = [ "${installer}.service" ];
                    serviceConfig = {
                      User = "root";
                      Group = "root";
                    };
                  };
                  "microvm-virtiofsd@${slot}" = {
                    requires = [ "${installer}.service" ];
                    serviceConfig = {
                      Slice = slice;
                      RestrictAddressFamilies = [ "AF_UNIX" ];
                      IPAddressDeny = "any";
                    };
                  };
                }
                // lib.optionalAttrs (trustedEgress != null) {
                  ${egressUnit} = {
                    description = "Trusted egress source for Forgejo one-job slot ${slot}";
                    # Started only by slotctl `egress trusted`, after delivery to a running VM.
                    # Stops with the VM (BindsTo) or its address (the start script's
                    # watch), and restarts with the guard, whose stop/start reorders
                    # the NAT chain; follows its reloads too.
                    bindsTo = [ "${vm}.service" ];
                    partOf = [ "${guard}.service" ];
                    after = [
                      "${vm}.service"
                      "${guard}.service"
                    ];
                    unitConfig.ReloadPropagatedFrom = [ "${guard}.service" ];
                    serviceConfig = {
                      Type = "notify";
                      NotifyAccess = "all";
                      Restart = "no";
                      ExecStart = egressStart;
                      ExecReload = egressReload;
                      ExecStop = egressStop;
                      # Also after a failed or timed-out ExecStop.
                      ExecStopPost = egressStop;
                      TimeoutStartSec = "20s";
                      # iptables waits up to 5 s for the xtables lock per call. Each of
                      # ExecStop and ExecStopPost gets this; the cleanup unit allows both.
                      TimeoutStopSec = "25s";
                    };
                  };
                  ${cleanupUnit} = {
                    description = "Remove trusted egress leftovers of Forgejo one-job slot ${slot}";
                    # Retried every idle pass; like the installer, never start-limit-hit.
                    unitConfig.StartLimitIntervalSec = 0;
                    # Started by slotctl withdraw and scrub; fails while anything is left.
                    serviceConfig = {
                      Type = "oneshot";
                      ExecStart = egressCleanup;
                      # Inside slotctl's 70 s wait and the remote sandbox's 95 s.
                      TimeoutStartSec = "60s";
                    };
                  };
                }
                // lib.optionalAttrs allowOffline {
                  ${inhibitUnit} = {
                    description = "Inhibit idle sleep while Forgejo one-job slot ${slot} is running";
                    bindsTo = [ "${vm}.service" ];
                    partOf = [ "${vm}.service" ];
                    serviceConfig = {
                      Type = "simple";
                      ExecStart = "${lib.getExe' pkgs.systemd "systemd-inhibit"} --what=sleep --mode=block --who=forgejo-ephemeral --why=\"CI job running in ${slot}\" ${lib.getExe' pkgs.coreutils "sleep"} infinity";
                    };
                  };
                }
                // lib.optionalAttrs protectSlot (
                  lib.genAttrs [ "microvm-tap-interfaces@${slot}" "microvm-pci-devices@${slot}" ] (_: {
                    overrideStrategy = "asDropin";
                  })
                )
              );
        };
      slotctlSlots = lib.mapAttrs (_: data: data.slotctlEntry) localSlots;
      slotctlConfig = pkgs.writeText "${hostName}-slotctl.json" (
        builtins.toJSON { slots = slotctlSlots; }
      );
      # Both entry points use the same compiled binary with systemctl paths
      # linked in and host paths fixed in each wrapper. The caller can choose a
      # declared slot and verb, never the config or systemctl.
      # One program whether or not sccache is delivered: it always knows (and
      # scrubs) the sccache names, and accepts that file only with trusted egress.
      dispatcherBinary = lib.getExe (pkgs.callPackage ./forgejo-dispatcher/_package.nix { });
      slotctlBinary = lib.getExe (pkgs.callPackage ./forgejo-slotctl/_package.nix { });
      slotctl = pkgs.writeShellScript "forgejo-slotctl" ''
        unset SLOTCTL_FORCED_LAUNCHERS GODEBUG GOTRACEBACK
        SLOTCTL_CONFIG=${slotctlConfig} SLOTCTL_SELF=${placeholder "out"} exec ${slotctlBinary} "$@"
      '';
      forcedCommand = import ./_forgejo-slotctl-forced-command.nix {
        inherit lib pkgs slotctlBinary;
        launchers = lib.mapAttrs (_: data: "${data.remoteAction}") localSlots;
      };
      # Under /etc: the stable path root's forced command names (see the
      # authorized key below for why).
      forcedCommandEtc = "forgejo-slotctl/forced-command";
      # A single ed25519 key per file; don't copy comments or arbitrary lines
      # into either the server's authorized_keys or the client's known_hosts.
      readEd25519 =
        path:
        let
          match = builtins.match "(ssh-ed25519 [A-Za-z0-9+/]+={0,2})( [^[:cntrl:]]*)?" (
            lib.trim (builtins.readFile path)
          );
        in
        if match != null then
          builtins.head match
        else
          throw "forgejoEphemeral: expected one ed25519 public key in ${toString path}.";
      sshClient =
        machine:
        let
          address = self.lib.hosts.${machine}.ip;
          hostKey = readEd25519 (self.lib.vars.machine machine "openssh" "ssh.id_ed25519.pub");
          knownHosts = pkgs.writeText "${machine}-slotctl-known-hosts" "${address} ${hostKey}\n";
          sshConfig = pkgs.writeText "${machine}-slotctl-ssh-config" ''
            Host slot-host
              HostName ${address}
              User root
              BindAddress ${self.lib.hosts.${hostName}.ip}
              BatchMode yes
              PreferredAuthentications publickey
              IdentitiesOnly yes
              IdentityAgent none
              ForwardAgent no
              ClearAllForwardings yes
              StrictHostKeyChecking yes
              HostKeyAlgorithms ssh-ed25519
              UserKnownHostsFile ${knownHosts}
              GlobalKnownHostsFile none
              UpdateHostKeys no
              ControlMaster auto
              ControlPersist 60
              ConnectTimeout 5
              ServerAliveInterval 10
              ServerAliveCountMax 2
          '';
        in
        pkgs.writeShellScript "${machine}-slotctl-ssh" ''
          set -eu
          exec ${lib.getExe' pkgs.openssh "ssh"} -T -F ${sshConfig} \
            -i "$CREDENTIALS_DIRECTORY/slotctl-ssh-key" -S "$RUNTIME_DIRECTORY/s" \
            slot-host -- "$1"
        '';
      sshClients = lib.genAttrs (lib.unique (
        builtins.filter (machine: machine != hostName) (builtins.attrValues serves)
      )) sshClient;
      # Keep the live Ryza pilot's state and pause marker through the upgrade.
      legacyDispatcher = slot: machine: hostName == "ryza" && machine == "ryza" && slot == "ryza-eph-1";
      stateName =
        slot: machine: if legacyDispatcher slot machine then dispatch else "${dispatch}-${slot}";
      runtimeName =
        slot: machine: if legacyDispatcher slot machine then dispatch else "forgejo-ephemeral-${slot}";
      stateDirs = lib.mapAttrs (slot: machine: "/var/lib/${stateName slot machine}") serves;
      claimStates = pkgs.writeText "${hostName}-forgejo-ephemeral-claim-states.json" (
        builtins.toJSON stateDirs
      );
      mkDispatcher =
        slot: machine:
        let
          local = machine == hostName;
          data = localSlots.${slot};
          class = classFor inventory.${machine}.slots.${slot};
          vmDeadline = vmStartSeconds + class.hostMinutes * 60 + vmStopSeconds;
          state = stateName slot machine;
          runtime = runtimeName slot machine;
          deps = lib.optionals local data.dependencies;
          transport = if local then "--slotctl ${slotctl}" else "--ssh-command ${sshClients.${machine}}";
        in
        {
          overrideStrategy = "asDropin";
          wantedBy = [ "multi-user.target" ];
          requires = deps;
          after = deps;
          serviceConfig =
            (
              if local then
                data.sandbox
              else
                {
                  InaccessiblePaths = inaccessibleVMs null;
                  CapabilityBoundingSet = "";
                }
            )
            // {
              ExecStart = lib.concatStringsSep " " (
                [
                  dispatcherBinary
                  "--slot ${slot} --machine ${machine} ${transport}"
                  "--pools ${classPoolsFile slot machine}"
                  "--state-dir ${stateDirs.${slot}} --pause-file /run/${runtime}/pause"
                  "--host-pause-file ${runRoot}/pause --claim-states ${claimStates}"
                  "--untrusted-limit ${toString untrustedLimitSeconds}"
                  "--vm-deadline ${toString vmDeadline}"
                ]
                ++ lib.optional cfg.trustedJobs.enable "--trusted-jobs"
                # The slot host has a second source; used only for delivered runs.
                ++ lib.optional (trustedSource machine != null) "--trusted-egress"
                ++ lib.optional (inventory.${machine}.slots.${slot}.trustedOnly or false) "--trusted-only"
                ++ lib.optional (inventory.${machine}.allowOffline or false) "--allow-offline"
              );
              LoadCredential =
                lib.optional (!local)
                  "slotctl-ssh-key:${config.clan.core.vars.generators.${sshGenerator}.files.id_ed25519.path}";
              StateDirectory = state;
              RuntimeDirectory = runtime;
            };
        };
      slotDefinitions = f: lib.mkMerge (lib.mapAttrsToList (_: f) localSlots);
      indexes = lib.mapAttrsToList (_: data: data.spec.index) localSlots;
    in
    {
      imports = [
        # A path module, so a second import elsewhere on the host
        # would load it only once.
        self.inputs.microvm.nixosModules.host
        self.nixosModules.ci-credentials
        (import ./_forgejo-ephemeral-trusted.nix {
          inherit
            cfg
            localSlots
            dispatch
            dispatching
            cacheHost
            ;
        })
      ];

      options.services.imperium.forgejoEphemeral = {
        enable = lib.mkEnableOption "the Forgejo one-job slots hosted or dispatched by this machine";
        inventory = lib.mkOption {
          type = lib.types.attrs;
          default = self.lib.ciSlots;
          defaultText = lib.literalExpression "self.lib.ciSlots";
          description = "Shared slot inventory (modules/rites/_ci-slots.nix). A host's dispatcher defaults to itself.";
        };
        nodeMemory = lib.mkOption {
          type = lib.types.nullOr lib.types.ints.positive;
          default = null;
          description = ''
            GiB of a bare-metal cluster node's CI memory (taghmata/node.nix): the
            size of its large slot's guest, which kubelet's system-reserved holds
            back. Slots on such a node take their memory from here, never from
            _ci-slots.nix.
          '';
        };
        dispatcherPublicKeyFile = lib.mkOption {
          type = lib.types.nullOr lib.types.path;
          default =
            if remoteServer then self.lib.vars.machine sourceDispatcher sshGenerator "id_ed25519.pub" else null;
          description = "Public slotctl key of the assigned dispatcher, used only on a remote slot host.";
        };
        trustedJobs.enable = lib.mkEnableOption ''
          delivering the CI signing key and ncps upload netrc to jobs whose exact run matches
          the pool's trust allowlist and default-branch policy. The PAT then also needs read:repository
          and, for organization team member lookups, read:organization (included in write:organization).
          For remote slots enable on both sides. See _forgejo-ephemeral-trusted.nix'';
        pools = mkOption {
          type = types.attrsOf (
            types.submodule {
              options = {
                forge = mkOption {
                  type = types.enum (builtins.attrNames forgeHosts);
                  description = "Forgejo instance hosting this queue.";
                };
                scope = mkOption {
                  type = types.attrsOf forgejoLogin;
                  description = ''
                    Exactly one queue owner: { user = "login"; } or { org = "organization"; }.
                    The forge's PAT needs write:user and must belong to the user pool's account,
                    or to manjo if the forge only has org pools. Listing jobs and listing,
                    registering, and deleting org runners also require that the PAT belongs to
                    an organization owner and has write:organization.
                  '';
                };
                labels = mkOption {
                  type = types.listOf (types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,63}");
                  description = "Accepted runs-on labels. A job must request exactly one of these.";
                };
                dispatch = mkOption {
                  type = types.either (types.enum [ "owner" ]) (types.nonEmptyListOf types.ints.positive);
                  description = ''Repositories to dispatch: "owner" for the whole scope, or a list of numeric repo IDs.'';
                };
                maxSlots = mkOption {
                  type = types.ints.positive;
                  default = lib.max 1 (lib.length dispatcherNames);
                  description = "Maximum simultaneous slot claims for this pool. Defaults to the number of slots served.";
                };
                publicRepos = mkOption {
                  type = types.bool;
                  default = false;
                  description = ''
                    Whether every repository in this pool is public. Defaults to false (fail
                    closed): a pool declares it only after its repositories were checked. Non-public pools must
                    never enable read-write sccache on the shared sccache-ci bucket because
                    untrusted jobs hold a read-only key to it; give them a separate bucket
                    and key if they ever need cache writes.
                  '';
                };
                sccache = {
                  enable = lib.mkEnableOption "the trusted CI-only sccache bucket for jobs from this pool";
                  readOnly.enable = lib.mkEnableOption "the read-only CI sccache key for untrusted jobs from this pool";
                };
                trust.repos = mkOption {
                  type = types.attrsOf (
                    types.submodule {
                      options = {
                        owner = mkOption {
                          type = forgejoLogin;
                          description = "Expected repository owner (must match the pool's scope).";
                        };
                        name = mkOption {
                          type = forgejoRepoName;
                          description = "Expected repository name.";
                        };
                        schedules = mkOption {
                          type = types.bool;
                          default = false;
                          description = ''
                            Trust this repository's scheduled runs. Forgejo re-creates every schedule
                            on any default-branch push and runs it as forgejo-actions, so this trusts
                            whoever last wrote the default branch, not trust.users. Enable only where
                            the trust.repos precondition holds and a schedule needs the cache.
                          '';
                        };
                        pullRequests = mkOption {
                          type = types.bool;
                          default = false;
                          description = ''
                            Trust this repository's owner same-repo pull_request runs (branch flow AND
                            AGit refs/for). A run qualifies only when its poster, sender and trigger user
                            all equal the pinned trust user AND each other, the head and base repo equal
                            this repo, the base is the default branch, the action is opened or
                            synchronized, the flow matches is_fork_pull_request, head.sha equals the run
                            commit, payload number equals pull_request.number, and a live re-read of the
                            PR before delivery still shows it open with the same poster, flow, base,
                            repo and head. Forgejo (v17) marks every AGit PR is_fork_pull_request=true,
                            lets any read-only account push refs/for, and allows direct force-push of an
                            AGit head refs/pull/N/head by code-write or the poster, so the identity pins
                            plus WriterGap (no writer outside trust.users) and head.sha==commit_sha are
                            the boundary, not the fork flag, head==base, or a branch-name prefix. Trusted
                            PR runs deliver the ncps upload pair but NEVER the RW sccache key (they use
                            the boot-staged read-only credential when sccache.readOnly is provisioned)
                            and skip trusted egress (ncps and RO sccache reach their endpoints from the
                            untrusted source). Owner accepts that PR outputs are signed before review.
                            Enable only where the trust.repos precondition holds.
                          '';
                        };
                      };
                    }
                  );
                  default = { };
                  description = ''
                    Repositories eligible for trusted jobs, keyed by numeric repo ID. List a repository
                    only if nobody outside trust.users can write its default branch: the personal repo
                    owner, write/admin collaborators, and all members of every team with access on an
                    org repo must be in trust.users. Require an exact-name branch protection rule for the
                    default branch whose push and merge allowlists are subsets of trust.users with no
                    teams and no unprotected file patterns, no write deploy key, and not a pull mirror.
                    The dispatcher checks these conditions for every resolution. trust.users filters who
                    triggers a run, never who wrote the code it runs (see _forgejo-ephemeral-trusted.nix).
                    pullRequests additionally trusts the owner's own same-repo PR runs (see that option);
                    such runs upload to ncps but get read-only, never read-write, sccache.
                  '';
                };
                trust.users = mkOption {
                  type = types.listOf forgejoLogin;
                  default = [ ];
                  description = ''
                    Users whose pushes or workflow dispatches qualify for trust on allowlisted
                    repositories. Required when trust.repos is set. Logins are pinned to their account
                    IDs on startup with trust enabled, so a new account reusing a login is not trusted.
                    Removing a login from trust.users prunes its pin on restart.
                  '';
                };
              };
            }
          );
          default = { };
          description = "Forgejo queues on this dispatcher. The large class can override the accepted labels.";
        };
        egressAddress = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          readOnly = true;
          default = if hosted then self.lib.lan.${host.egress.untrusted} else null;
          description = "Dedicated SNAT source of this host's slots. The host's uplink must carry it as a /32.";
        };
        egressTrustedAddress = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          readOnly = true;
          default = if hosted then trustedSource hostName else null;
          description = ''
            Second SNAT source of this host's slots, used only by delivered trusted runs, or null.
            The host's uplink must carry it as a /32 with IPv4 duplicate address detection.
          '';
        };
        internal = lib.mkOption {
          internal = true;
          readOnly = true;
          type = lib.types.attrs;
          default = {
            slots = lib.mapAttrs (_: data: {
              inherit (data)
                slotDirs
                prepareDirs
                runnerMinutes
                netMBps
                varGiB
                tap
                shapePreflight
                ioPreflight
                writeMBps
                ;
              inherit
                pickupSeconds
                shapeTap
                shapeCheck
                ioCheck
                ;
            }) localSlots;
            remotePropertyNames = lib.mapAttrs (_: data: builtins.attrNames data.remoteProperties) localSlots;
            remoteActions = lib.mapAttrs (_: data: data.remoteAction) localSlots;
            egress = lib.mapAttrs (
              _: data:
              lib.optionalAttrs (cfg.egressTrustedAddress != null) {
                unit = data.egressUnit;
                inherit (data) cleanupUnit;
                rule = data.egressRule;
                pattern = data.egressPattern;
                scripts = {
                  inherit (data)
                    egressStart
                    egressReload
                    egressStop
                    egressCleanup
                    egressPreflight
                    ;
                };
              }
            ) localSlots;
            inherit
              slotctlSlots
              sshClients
              poolsFile
              trustedEgressHosts
              forcedCommand
              forcedCommandEtc
              ;
            inherit largePoolsFile trustedLargePoolsFile;
            inherit untrustedLimitSeconds pickupSeconds expiryBootMarginMinutes;
          };
          description = "Slot, pool, and transport details for checks.";
        };
      };

      config = lib.mkMerge [
        # Override the upstream option default (true), but not another host
        # module's mkDefault opt-in.
        { microvm.host.enable = lib.mkOverride 1100 false; }
        (lib.mkIf cfg.enable {
          assertions = [
            {
              assertion = hosted || dispatching;
              message = "forgejoEphemeral: ${hostName} must host or dispatch a slot in the inventory.";
            }
            {
              assertion = dispatching == (cfg.pools != { });
              message = "forgejoEphemeral: dispatchers must configure at least one pool; slot-only hosts must not configure pools.";
            }
            {
              assertion = allUnique (
                map (pool: [
                  pool.forge
                  (lib.mapAttrs (_: lib.toLower) pool.scope)
                ]) pools
              );
              message = "forgejoEphemeral: pool queue identities (forge, scope kind, and case-insensitive owner) must be unique.";
            }
            {
              assertion = allUnique (map (pool: pool.forge) userPools);
              message = "forgejoEphemeral: a forge can have at most one user scope because it uses one PAT.";
            }
            {
              assertion = lib.length (lib.unique (lib.mapAttrsToList dispatcherFor inventory)) <= 1;
              message = "forgejoEphemeral: every inventory entry must use the same dispatcher machine.";
            }
            {
              assertion = lib.length (lib.unique sccacheTrustUsers) <= 1;
              message = "forgejoEphemeral: sccache-enabled pools must have identical trust.users; use separate buckets with separate keys for different trust domains.";
            }
            {
              assertion =
                lib.all (
                  slot:
                  builtins.match "[a-z][a-z0-9-]{0,62}" slot != null && slot != "ryza" && !lib.hasSuffix "-trust" slot
                ) allSlotNames
                && lib.length (lib.unique allSlotNames) == lib.length allSlotNames;
              message = "forgejoEphemeral: slot names must be unique, match [a-z][a-z0-9-]{0,62}, and not be ryza or end in -trust.";
            }
            {
              assertion =
                lib.all (index: index >= 1 && index <= 253) indexes
                && lib.length (lib.unique indexes) == lib.length indexes;
              message = "forgejoEphemeral: slot indexes on ${hostName} must be unique and between 1 and 253.";
            }
          ]
          ++ lib.optionals dispatching (poolAssertions ++ classPoolAssertions);
          systemd.tmpfiles.rules = lib.optional dispatching "d ${runRoot} 0700 root root - -";
        })
        (lib.mkIf (cfg.enable && hosted) {
          assertions = [
            {
              assertion = config.networking.firewall.enable && !config.networking.nftables.enable;
              message = "forgejoEphemeral needs the iptables firewall (networking.firewall without nftables).";
            }
            {
              # The label rule (_ci-toolset.nix) requires a compatible toolset.
              assertion = lib.all (p: builtins.elem p (slotToolset pkgs)) (ciToolset pkgs);
              message = "forgejoEphemeral: the slot's PATH must carry the whole shared CI toolset (_ci-toolset.nix).";
            }
            {
              assertion =
                !nodeHost
                || (
                  cfg.nodeMemory != null
                  && lib.all (spec: !(spec ? memory) || spec.memory == cfg.nodeMemory) (
                    builtins.attrValues (host.slots or { })
                  )
                );
              message = "forgejoEphemeral: a node slot's memory is services.imperium.forgejoEphemeral.nodeMemory (kubelet's system-reserved, taghmata/node.nix); set it there and leave it out of _ci-slots.nix.";
            }
            {
              # Node slot images are opened with O_DIRECT (volumes.direct).
              assertion = !nodeHost || (config.fileSystems."/mnt/storage".fsType or null) == "ext4";
              message = "forgejoEphemeral: node slots open their images with O_DIRECT, which needs /mnt/storage on ext4 (not btrfs with data checksums).";
            }
            {
              # Caddy on the guard tells slot sources apart only by address.
              assertion =
                lib.all egressSourceFree egressNames && allUnique (map (name: self.lib.lan.${name}) egressNames);
              message = "forgejoEphemeral: slot SNAT sources must be unique across slot hosts and each its own chart address: no host, other lan entry or VIP.";
            }
            {
              assertion = !usesDummySnat || host.egress.interface != host.uplink;
              message = "forgejoEphemeral: egress.interface must be a separate dummy interface, not the uplink ${host.uplink}.";
            }
            {
              assertion =
                (host.pauseFile or null) == null
                || (
                  builtins.isString host.pauseFile
                  && lib.hasPrefix "/" host.pauseFile
                  && host.pauseFile != "/"
                  && !lib.hasSuffix "/" host.pauseFile
                );
              message = "forgejoEphemeral: host pauseFile must be an absolute file path.";
            }
            {
              assertion = lib.all (
                spec: !(spec.trustedOnly or false) || (cfg.trustedJobs.enable && cfg.egressTrustedAddress != null)
              ) (builtins.attrValues (host.slots or { }));
              message = "forgejoEphemeral: trusted-only slots on ${hostName} require trustedJobs and egress.trusted.";
            }
            {
              assertion = lib.all (
                spec:
                !((spec.class or null) == "workstation" || hostName == "phalanx")
                || ((spec.trustedOnly or false) && cfg.trustedJobs.enable && cfg.egressTrustedAddress != null)
              ) (builtins.attrValues (host.slots or { }));
              message = "forgejoEphemeral: workstation slots on ${hostName} must set trustedOnly = true and require trustedJobs and egress.trusted.";
            }
          ];
          users = slotDefinitions (data: data.users);
          microvm.vms = slotDefinitions (data: data.microvm.vms);
          systemd.network.networks = lib.mkMerge [
            (slotDefinitions (data: data.systemd.network.networks))
            (lib.mkIf (usesDummySnat && !nodeHost) {
              "10-${host.egress.interface}" = {
                matchConfig.Name = host.egress.interface;
                linkConfig.Unmanaged = true;
              };
            })
          ];
          networking.networkmanager.unmanaged =
            lib.mkIf (config.networking.networkmanager.enable && !nodeHost)
              (
                [ "interface-name:vm-eph-*" ]
                ++ lib.optional usesDummySnat "interface-name:${host.egress.interface}"
              );
          systemd.slices = lib.mkMerge [
            (slotDefinitions (data: data.systemd.slices))
            {
              # systemd nests every forgejo-ephemeral*.slice in forgejo.slice,
              # and that parent is what competes at the cgroup root with
              # kubepods.slice (157 on a 4-CPU node) and system.slice (100).
              # A weight on the slot slices would only rank them among
              # themselves. 20 leaves pods and host services most of a
              # contended CPU (2026-11-30: luna starved at 100); an idle CPU
              # still lets a slot use its whole CPUQuota. Slices are never
              # restarted on a switch, so a running VM keeps running.
              forgejo.sliceConfig.CPUWeight = 20;
            }
          ];
          systemd.services = lib.mkMerge [
            (slotDefinitions (data: data.systemd.services))
            standaloneSnatServices
          ];
          systemd.tmpfiles.settings."10-microvm" = slotDefinitions (
            data: data.systemd.tmpfiles.settings."10-microvm"
          );
          systemd.tmpfiles.rules = [
            # The installer also creates this root-owned parent.
            "d ${credParent} 0755 root root - -"
            "d ${lockRoot} 0700 root root - -"
          ]
          ++ lib.optional (
            (host.pauseFile or null) != null
          ) "d ${builtins.dirOf host.pauseFile} 0770 root wheel - -"
          ++ lib.concatMap (
            slot:
            let
              credentials = slotCredentials slot;
            in
            [ "f ${lockRoot}/${slot}.lock 0600 root root - -" ]
            # An optional inaccessible path would be skipped if its peer's
            # installer had not run yet when this namespace was created.
            ++ lib.optional (credentials != credParent) "d ${credentials} 0755 root root - -"
          ) (builtins.attrNames localSlots);
          # The guard owns forwarding and SNAT; don't add its TAP to stock NAT.
          boot.kernel.sysctl."net.ipv4.conf.all.forwarding" = lib.mkDefault true;
          microvm.host.enable = true;
          # For the docs/manual.md checks of the trusted flows (the unit has its own copy).
          environment.systemPackages = lib.optional (cfg.egressTrustedAddress != null) pkgs.conntrack-tools;
        })
        (lib.mkIf (cfg.enable && dispatching) {
          assertions = lib.concatLists (
            lib.mapAttrsToList (
              slot: machine:
              let
                spec = inventory.${machine}.slots.${slot};
                isWorkstation = (spec.class or null) == "workstation" || machine == "phalanx";
              in
              lib.optionals (spec.trustedOnly or false) [
                {
                  assertion = cfg.trustedJobs.enable && trustedSource machine != null;
                  message = "forgejoEphemeral: trusted-only slot ${slot} on ${machine} requires trustedJobs and egress.trusted.";
                }
                {
                  assertion = lib.filterAttrs (_: pool: pool.trust.repos != { }) cfg.pools != { };
                  message = "forgejoEphemeral: trusted-only slot ${slot} on ${machine} requires at least one pool with trust.repos.";
                }
              ]
              ++ lib.optional isWorkstation {
                assertion = (spec.trustedOnly or false) && cfg.trustedJobs.enable && trustedSource machine != null;
                message = "forgejoEphemeral: workstation slot ${slot} on ${machine} must set trustedOnly = true and requires trustedJobs and egress.trusted.";
              }
            ) serves
          );
          clan.core.vars.generators = lib.mapAttrs' (
            forge:
            {
              login,
              hasOrg,
              generator,
              ...
            }:
            let
              scopes = [
                "write:user"
              ]
              ++ lib.optional hasOrg "write:organization"
              ++ lib.optional cfg.trustedJobs.enable "read:repository";
              # Public only rejects non-public orgs on the org routes; user queues work with it.
              # It also disables repo-admin endpoints (Forgejo's public-repos authorization
              # reducer has AllowAdminOverride = false), so the trust checks' deploy-key,
              # branch protection and collaborator lists answer 403: with trust on, never
              # Public only.
              publicOnly = lib.optionalString (!hasOrg && !cfg.trustedJobs.enable) "Public only; ";
              scopesText =
                lib.concatStringsSep " and " scopes + lib.optionalString (scopes == [ "write:user" ]) " only";
            in
            lib.nameValuePair generator {
              share = false;
              prompts.token = {
                description = "Forgejo dispatcher PAT for ${login} on ${forgeHosts.${forge}} (${publicOnly}${scopesText})";
                type = "hidden";
              };
              files.token = {
                secret = true;
                owner = "root";
                group = "root";
                mode = "0400";
              };
              runtimeInputs = [ pkgs.coreutils ];
              script = ''
                cp "$prompts/token" "$out/token"
              '';
            }
          ) forgeSettings;
          # Only hosts with an ephemeral root (ryza) have this option.
          services = lib.optionalAttrs (options.services.imperium ? impermanence) {
            imperium.impermanence.directories = map (directory: {
              inherit directory;
              user = "root";
              group = "root";
              mode = "0700";
            }) (builtins.attrValues stateDirs);
          };
          systemd.tmpfiles.rules = [ "d ${claims} 0700 root root - -" ];
          systemd.services = {
            "${dispatch}@" = {
              description = "Dispatch Forgejo jobs to slot %i";
              # NixOS links wantedBy to the instance filename; an asDropin
              # definition only creates the .d directory, so link the filename
              # itself to the real template as systemctl enable would.
              aliases = map (name: "${name}.service") dispatcherNames;
              wants = [ "network-online.target" ];
              after = [
                "network-online.target"
                "systemd-tmpfiles-setup.service"
              ];
              serviceConfig =
                commonSandbox
                // {
                  Type = "exec";
                  LoadCredential = lib.mapAttrsToList (
                    _:
                    {
                      credential,
                      generator,
                      ...
                    }:
                    "${credential}:${config.clan.core.vars.generators.${generator}.files.token.path}"
                  ) forgeSettings;
                  StateDirectoryMode = "0700";
                  RuntimeDirectoryMode = "0700";
                  RuntimeDirectoryPreserve = "yes";
                  ReadWritePaths = [ claims ];
                  RestrictAddressFamilies = [
                    "AF_INET"
                    "AF_INET6"
                    "AF_UNIX"
                  ];
                  Restart = "on-failure";
                  RestartSec = "7s";
                }
                // lib.optionalAttrs remoteClient {
                  # PID 1 copies only the declared LoadCredential sources
                  # into the unit's private credential directory before exec.
                  InaccessiblePaths = [
                    "-/run/secrets"
                    "-/run/secrets.d"
                    "-/var/lib/sops-nix"
                    "-/etc/ssh"
                  ];
                  PrivateDevices = true;
                  ProtectKernelTunables = true;
                  ProtectKernelModules = true;
                  ProtectKernelLogs = true;
                  ProtectControlGroups = true;
                  SystemCallFilter = [ "@system-service" ];
                  # Forge requests use HTTPS hostnames and normal DNS; the
                  # slot SSH endpoints alone have stable chart addresses.
                };
            };
          }
          // lib.mapAttrs' (
            slot: machine: lib.nameValuePair "${dispatch}@${slot}" (mkDispatcher slot machine)
          ) serves;
        })
        (lib.mkIf (cfg.enable && dispatching && sccacheActive && sccacheProvisioned) {
          systemd.services."${dispatch}@".serviceConfig.LoadCredential = [
            "sccache-credentials:${
              config.clan.core.vars.generators.${sccacheCiKey.generatorName}.files.credentials.path
            }"
          ];
        })
        (lib.mkIf (cfg.enable && dispatching && sccacheRoActive && sccacheRoProvisioned) {
          assertions = [
            {
              assertion =
                config.clan.core.vars.generators.${sccacheCiKey.roGeneratorName}.files.credentials.path
                != config.clan.core.vars.generators.${sccacheCiKey.generatorName}.files.credentials.path;
              message = "forgejoEphemeral: sccache-ci RW and RO LoadCredential source paths must differ.";
            }
          ];
          systemd.services."${dispatch}@".serviceConfig.LoadCredential = [
            "sccache-ro-credentials:${
              config.clan.core.vars.generators.${sccacheCiKey.roGeneratorName}.files.credentials.path
            }"
          ];
        })
        (lib.mkIf (cfg.enable && remoteClient) {
          clan.core.vars.generators.${sshGenerator} = {
            share = false;
            files.id_ed25519 = {
              secret = true;
              owner = "root";
              group = "root";
              mode = "0400";
            };
            files."id_ed25519.pub".secret = false;
            runtimeInputs = [ pkgs.openssh ];
            script = ''
              ssh-keygen -q -t ed25519 -N "" -C "forgejo-slotctl@${hostName}" -f "$out/id_ed25519"
            '';
          };
        })
        (lib.mkIf (cfg.enable && remoteServer) {
          assertions = [
            {
              assertion = builtins.hasAttr sourceDispatcher self.lib.hosts;
              message = "forgejoEphemeral: give ${sourceDispatcher} a source IP in the network chart.";
            }
            {
              assertion =
                config.services.openssh.enable && config.services.openssh.settings.PermitRootLogin != "no";
              message = "forgejoEphemeral: remote slotctl requires an existing SSH policy permitting forced root keys.";
            }
          ];
          # The key's forced command is a fixed /etc path, not the store path.
          # The dispatcher multiplexes its SSH sessions (ControlMaster), and
          # sshd binds the forced command string at authentication: with a
          # store path, every session on a master opened before a slot-host
          # deploy kept running the OLD slotctl and config (2026-12-05: a new
          # expiry config never applied), and that path is eventually
          # garbage-collected (exit 127). The /etc path resolves through
          # /etc/static on each exec, so it always runs the current wrapper,
          # whatever the master's age. Masters bound to an older store path
          # still need one reconnect (restart the dispatchers once).
          environment.etc.${forcedCommandEtc}.source = forcedCommand;
          users.users.root.openssh.authorizedKeys.keys = [
            ''command="/etc/${forcedCommandEtc}",restrict,from="${
              self.lib.hosts.${sourceDispatcher}.ip
            }" ${readEd25519 cfg.dispatcherPublicKeyFile}''
          ];
        })
      ];
    };
}
