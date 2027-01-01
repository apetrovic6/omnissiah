# HOM-204: one derivation per bounded group of takeover fixtures.
{
  self,
  pkgs,
  lib,
  historical,
  machinesWorkflow,
  preLargeMachines,
  noLargeSlot,
  largeNodes,
  nodeData,
  nodeEval,
  nodeOn,
  nodeHosts,
  nodeDispatchers,
}:
let
  data =
    args:
    let
      inventory = import ../rites/_ci-slots.nix (
        {
          takeover = true;
          ryzaSlots = 2;
          nodes = { };
        }
        // args
      );
    in
    inventory
    // {
      dispatcher = inventory.dispatcher // {
        trustedJobs = false;
        remote = true;
        host = "cerberus";
        sccacheCi = false;
        # The default-flip state this fixture models; the live
        # fleet turned it on in #86, and protectedRyza covers that.
        protectStdSlots = false;
      };
      hosts = lib.recursiveUpdate inventory.hosts { ryza.egress.trusted = null; };
    };
  # Trust and trusted egress off: refused without the acknowledgement.
  on = data { };
  ack = data { untrustedTakeover = true; };
  threeSlots = data {
    ryzaSlots = 3;
    ryzaMemory = 28;
  };
  off = data { takeover = false; };
  trusted = fleet: fleet // { trustedJobs = true; };
  egressOn = hosts: lib.recursiveUpdate hosts { ryza.egress.trusted = "ryza-eph-trusted"; };
  # The live shape: trust and trusted egress on.
  live = {
    dispatcher = trusted on.dispatcher;
    hosts = egressOn on.hosts;
  };
  pr11 = machinesWorkflow;
  machinesYml = preLargeMachines;
  eval =
    host: fleet: slots: workflow: modules:
    (self.nixosConfigurations.${host}.extendModules {
      specialArgs = {
        ciDispatcher = fleet;
        ciSlots = slots;
        ciNodes = historical.nodes;
        ciMachinesWorkflow = workflow;
      };
      inherit modules;
    }).config;
  failures = cfg: map (a: a.message) (builtins.filter (a: !a.assertion) cfg.assertions);
  refuses = reason: cfg: lib.any (lib.hasInfix reason) (failures cfg);
  clean = cfg: failures cfg == [ ] && builtins.isString cfg.system.build.toplevel.drvPath;
  # The live takeover on the PR 11 workflow (Machines on
  # `nix-machines`, which this fixture's dispatcher refuses only
  # because it has no node slot: onlyNoLarge).
  sc = eval "ryza" live.dispatcher live.hosts pr11 [ ];
  cc = eval "cerberus" live.dispatcher live.hosts pr11 [ ];
  # The same with 3 slots.
  sc3 = eval "ryza" (trusted threeSlots.dispatcher) (egressOn threeSlots.hosts) pr11 [ ];
  cc3 = eval "cerberus" (trusted threeSlots.dispatcher) (egressOn threeSlots.hosts) pr11 [ ];
  retiredVMs = [
    "ryza-ci-ugalabugala"
    "ryza-ci-noosphere"
  ];
  ciVars = [
    "forgejo-runner-ugalabugala"
    "forgejo-runner-noosphere"
    "nix-ci-signing-key"
    "ncps-upload-auth"
    "sccache-garage-key"
  ];
  hasCiVar = cfg: lib.filter (var: cfg.clan.core.vars.generators ? ${var}) ciVars;
  guestUnits =
    cfg:
    builtins.filter (name: lib.any (vm: lib.hasSuffix vm name) retiredVMs) (
      builtins.attrNames cfg.systemd.services
    );
  poolsOf = cfg: cfg.services.imperium.forgejoEphemeral.pools;
  pools = poolsOf cc;
  sliceOf = cfg: name: cfg.systemd.slices.${name}.sliceConfig;
  hidden = cfg: slot: cfg.systemd.services."microvm@${slot}".serviceConfig.InaccessiblePaths;
  # PR 13 M1 on Ryza's std slots: only after the operator's opt-in,
  # so the merge keeps the live units (OOM victim first, MemoryHigh).
  protectedRyza = eval "ryza" (live.dispatcher // { protectStdSlots = true; }) live.hosts pr11 [ ];
  ryzaProtection =
    cfg:
    map
      (
        slot:
        let
          index = cfg.services.imperium.forgejoEphemeral.inventory.ryza.slots.${slot}.index;
          slice = sliceOf cfg "forgejo-ephemeral${lib.optionalString (index != 1) (toString index)}";
        in
        {
          memory = cfg.services.imperium.forgejoEphemeral.inventory.ryza.slots.${slot}.memory;
          oom = map (unit: cfg.systemd.services.${unit}.serviceConfig.OOMScoreAdjust or null) [
            "microvm@${slot}"
            "microvm-virtiofsd@${slot}"
            "microvm-tap-interfaces@${slot}"
            "microvm-pci-devices@${slot}"
          ];
          high = slice.MemoryHigh or null;
          inherit (slice) MemoryMax;
        }
      )
      [
        "ryza-eph-1"
        "ryza-eph-2"
      ];
  machinesRefused = "so machines.yml must be readable and off";
  withMachines = fleet: workflow: eval "cerberus" fleet on.hosts workflow [ ];
  trustRefused = "taking `nix` requires dispatcher.trustedJobs";
  # Ryza-side checks for both slot counts.
  ryzaOk =
    cfg: slots:
    clean cfg
    && !(cfg.services.imperium.sccache.enable or false)
    && builtins.attrNames cfg.microvm.vms == slots
    && guestUnits cfg == [ ]
    && hasCiVar cfg == [ ]
    && !(lib.any (name: lib.any (var: lib.hasInfix var name) ciVars) (
      builtins.attrNames cfg.sops.secrets
    ))
    && builtins.attrNames cfg.services.imperium.forgejoEphemeral.internal.slotctlSlots == slots
    # Each std slice is 2 vCPU; ryza-eph-1 is 5 GiB and the
    # 8 GiB planner ryza-eph-2 is 9 GiB (guest + 1 for QEMU).
    && lib.all (
      slot:
      let
        spec = cfg.services.imperium.forgejoEphemeral.inventory.ryza.slots.${slot};
        index = spec.index;
        slice = sliceOf cfg "forgejo-ephemeral${lib.optionalString (index != 1) (toString index)}";
      in
      slice.CPUQuota == "200%"
      && slice.MemoryMax == "${toString (spec.memory + 1)}G"
      && cfg.systemd.network.networks ? "20-vm-eph-${toString index}"
      &&
        cfg.microvm.vms.${slot}.config.config.systemd.network.networks."10-uplink".address
        == [ "10.99.${toString (index + 1)}.2/24" ]
    ) slots
    # The retired guests' state stays hidden from every slot until removed by hand.
    && lib.all (
      slot:
      lib.all (
        vm:
        lib.all (path: builtins.elem path (hidden cfg slot)) [
          "-/var/lib/microvms/${vm}"
          "-/run/microvm-credentials/${vm}"
        ]
      ) retiredVMs
    ) slots;
  # This fixture fleet has no large node slot, so the dispatcher refuses
  # a nix-machines workflow, and only for that reason.
  onlyNoLarge = cfg: failures cfg != [ ] && lib.all (lib.hasInfix noLargeSlot) (failures cfg);
  cerberusShape =
    cfg: slots: labels:
    lib.all (
      slot:
      cfg.systemd.services ? "forgejo-ephemeral-dispatcher@${slot}"
      &&
        builtins.elem "forgejo-ephemeral-dispatcher@${slot}.service"
          cfg.systemd.services."forgejo-ephemeral-dispatcher@".aliases
    ) slots
    &&
      lib.all (pool: (poolsOf cfg).${pool}.labels == labels && (poolsOf cfg).${pool}.dispatch == "owner")
        [
          "ugalabugala"
          "noosphere-user"
        ]
    && lib.all (
      pool:
      pool.maxSlots == lib.length slots
      && !(builtins.elem "nix-machines" pool.labels)
      && !(builtins.elem "nix-kvm" pool.labels)
    ) (builtins.attrValues (poolsOf cfg));

  check =
    name: value:
    pkgs.writeText "forgejo-ephemeral-takeover-${name}.json" (
      builtins.unsafeDiscardStringContext (builtins.toJSON value)
    );

  ackEval = host: eval host ack.dispatcher ack.hosts pr11 [ ];
  trustGates =
    host:
    lib.all (cfg: refuses trustRefused cfg) [
      (eval host on.dispatcher on.hosts pr11 [ ])
      (eval host (trusted on.dispatcher) on.hosts pr11 [ ])
      (eval host on.dispatcher (egressOn on.hosts) pr11 [ ])
    ];

  # A node with its slot off (no CI at all since HOM-32 PR 14) and on.
  stage = node: nodeEval node (nodeData node { trustedEgress = true; }) true;
  nodeCutover =
    node:
    let
      staged = stage node;
      enabled = nodeHosts.${node};
      dispatcher = nodeDispatchers.${node};
      slot = "${node}-eph-1";
      baseFlags = staged.services.rke2.extraFlags;
      rke2 = cfg: {
        units = lib.genAttrs [ "rke2-server.service" "rke2-agent.service" ] (
          name: if cfg.systemd.units ? ${name} then toString cfg.systemd.units.${name}.unit else null
        );
        registries = toString cfg.environment.etc."rancher/rke2/registries.yaml".source;
        kernel = toString cfg.system.build.kernel;
        flags = cfg.services.rke2.extraFlags;
      };
      units = cfg: builtins.attrNames cfg.systemd.units;
      serviceDelta = from: to: {
        removed = lib.subtractLists (units to) (units from);
        added = lib.subtractLists (units from) (units to);
        changed = builtins.filter (
          name:
          to.systemd.units ? ${name}
          && toString from.systemd.units.${name}.unit != toString to.systemd.units.${name}.unit
        ) (units from);
      };
      enrollment = serviceDelta staged enabled;
      refused = nodeEval node (nodeOn node) false;
      refusedOnDispatcher = nodeEval self.lib.ciDispatcher.host (nodeOn node) false;
      noEgress = nodeEval node (nodeData node { slotsEnabled = true; }) true;
      # A node slot outside the remote Ryza takeover fleet.
      noTakeover =
        let
          d = nodeOn node;
        in
        nodeEval node (
          d
          // {
            dispatcher = d.dispatcher // {
              takeover = false;
            };
          }
        ) true;
      # No slot, no CI: nothing to protect, so no trust requirement.
      stagedWithoutTrust = nodeEval node (nodeData node { }) false;
      # Trust off needs both acknowledgements: the node's, and the
      # fleet's for Ryza's std slots on `nix` (HOM-32 PR 16).
      ack =
        let
          d = nodeData node {
            slotsEnabled = true;
            untrustedTakeover = true;
          };
        in
        nodeEval node (
          d
          // {
            dispatcher = d.dispatcher // {
              untrustedTakeover = true;
            };
          }
        ) false;
      internal = dispatcher.services.imperium.forgejoEphemeral.internal;
      load = path: builtins.fromJSON path.text;
      exec =
        name:
        builtins.unsafeDiscardStringContext
          dispatcher.systemd.services."forgejo-ephemeral-dispatcher@${name}".serviceConfig.ExecStart;
      uses =
        file: name: lib.hasInfix (builtins.unsafeDiscardStringContext "--pools ${file} ") (exec name);
      stdPools = load internal.poolsFile;
      largePools = load internal.largePoolsFile;
      mesh = nodeEval self.lib.ciGuard (nodeOn node) true;
      matcher = mesh.services.caddy.extraConfig;
      # The cluster uplink's rendered networkd file, byte for byte.
      uplinkFile = cfg: toString cfg.environment.etc."systemd/network/40-enp1s0.network".source;
      addr = kind: self.lib.lan."${node}-eph${kind}";
      snat = enabled.systemd.services.forgejo-ephemeral-snat;
      # The slots' shared probe, built from the node's own pkgs (a path, not a build).
      probe = builtins.unsafeDiscardStringContext (
        lib.getExe (
          import ../rites/_address-probe.nix {
            inherit lib;
            inherit (self.nixosConfigurations.${node}) pkgs;
          }
        )
      );
      dummy = enabled.services.imperium.forgejoEphemeral.inventory.${node}.egress.interface;
      # `first` occurs in `text`, before the first `second`.
      before =
        first: second: text:
        lib.hasInfix second text && lib.hasInfix first (builtins.head (lib.splitString second text));
      # Every per-slot unit the host runs, the slot module's and microvm.nix's.
      slotUnits = [
        "microvm@${slot}"
        "microvm-virtiofsd@${slot}"
        "microvm-tap-interfaces@${slot}"
        "microvm-pci-devices@${slot}"
        "microvm-set-booted@${slot}"
        "install-microvm-${slot}"
        "forgejo-ephemeral-firewall"
        "forgejo-ephemeral-trusted-egress@${slot}"
        "forgejo-ephemeral-trusted-egress-cleanup@${slot}"
        "forgejo-ephemeral-snat"
      ];
      oom = cfg: name: cfg.systemd.services.${name}.serviceConfig.OOMScoreAdjust or null;
      cleanupUnit = "rke2-clean-dangling-store-links";
      hasCleanup =
        cfg:
        cfg.systemd.services ? ${cleanupUnit}
        && cfg.systemd.timers ? ${cleanupUnit}
        && cfg.systemd.services.nix-gc.unitConfig.OnSuccess == [ "${cleanupUnit}.service" ];
      cleanupScript = enabled.systemd.services.${cleanupUnit}.script;
      # A node slot may not size itself apart from the kubelet reservation.
      resized =
        let
          d = nodeOn node;
        in
        nodeEval node (
          d // { hosts = lib.recursiveUpdate d.hosts { ${node}.slots.${slot}.memory = memory + 1; }; }
        ) true;
      memory = if node == "luna" then 3 else 4;
      gc = cfg: {
        inherit (cfg.nix.gc) automatic options;
        minFree = cfg.nix.settings.min-free or null;
        maxFree = cfg.nix.settings.max-free or null;
      };

    in
    {
      transition =
        assert clean staged && clean enabled;
        # Toggling the slot never restarts rke2: same units, registries,
        # kernel and flags, the kubelet reservation (nodeMemory) included.
        assert rke2 staged == rke2 enabled;
        # The guest plus the slice's extra GiB for QEMU and virtiofsd.
        assert lib.last baseFlags == "--kubelet-arg=system-reserved=memory=${toString (memory + 1)}Gi";
        # Both lower kubepods.slice's memory.max or its eviction line
        # (taghmata/rke2/kubelet.nix): pin them per node, so a change
        # shows up here. Memory eviction on, rke2's fs thresholds kept.
        assert lib.all
          (
            cfg:
            cfg.services.rke2.extraKubeletConfig.evictionHard == {
              "memory.available" = "100Mi";
              "nodefs.available" = "5%";
              "imagefs.available" = "5%";
            }
            &&
              cfg.services.rke2.extraKubeletConfig.kubeReserved or null
              == (if node == "sol" then { memory = "1Gi"; } else null)
          )
          [
            staged
            enabled
          ];
        assert staged.nix.gc.automatic && gc staged == gc enabled;
        assert lib.all (cfg: !(cfg.services.imperium ? forgejoRunner)) [
          staged
          enabled
        ];
        assert !staged.microvm.host.enable && builtins.attrNames enabled.microvm.vms == [ slot ];
        assert hasCiVar enabled == [ ] && !(enabled.services.imperium.sccache.enable or false);
        # M3/M4: enp1s0's file (so its address list and order) never changes;
        # both /32s go on a routeless, networkd-unmanaged dummy instead.
        assert uplinkFile staged == uplinkFile enabled;
        assert enabled.systemd.network.networks."40-enp1s0".addresses == [ ];
        assert dummy == "dummy-ci-snat" && lib.hasPrefix "dummy" dummy && lib.stringLength dummy <= 15;
        assert enabled.systemd.network.networks."10-${dummy}".linkConfig.Unmanaged;
        assert
          !(staged.systemd.services ? forgejo-ephemeral-snat)
          && !(staged.systemd.network.networks ? "10-${dummy}");
        assert lib.all (kind: lib.hasInfix (addr kind) snat.script) [
          ""
          "-trusted"
        ];
        assert lib.all (part: lib.hasInfix part snat.script) [
          "${probe} enp1s0 \"$address\""
          "link add ${dummy} type dummy"
          "/32\" dev ${dummy}"
          "arp_ignore arp_filter"
        ];
        assert lib.hasInfix "link delete ${dummy}" snat.preStop;
        # H1: ARP for both /32s leaves only by enp1s0. The table goes in
        # before the addresses and out after the dummy, and gratuitous
        # ARP on enp1s0 follows the addresses.
        assert lib.hasInfix
          "arp saddr ip { ${addr ""}, ${addr "-trusted"} } oifname != \"enp1s0\" counter drop"
          snat.script;
        assert before "trap unclaim EXIT" "nft -f -" snat.script;
        assert before "nft -f -" "/32\" dev ${dummy}" snat.script;
        assert before "/32\" dev ${dummy}" "arping -q -U -c 2 -I enp1s0 \"$address\"" snat.script;
        assert before "arping -q -U" "trap - EXIT" snat.script;
        assert before "link delete ${dummy}" "delete table arp ci-snat" snat.preStop;
        # N3: tied to the uplink device, waits for its IPv4, retries.
        assert lib.all (unit: builtins.elem "sys-subsystem-net-devices-enp1s0.device" snat.${unit}) [
          "bindsTo"
          "after"
        ];
        assert snat.serviceConfig.Restart == "on-failure" && snat.serviceConfig.RestartSec == 10;
        assert lib.all (part: lib.hasInfix part snat.script) [
          "seq 60"
          "-4 -o address show dev enp1s0 scope global"
        ];
        assert lib.all
          (
            unit:
            builtins.elem "forgejo-ephemeral-snat.service"
              enabled.systemd.services.forgejo-ephemeral-firewall.${unit}
          )
          [
            "bindsTo"
            "after"
          ];
        # M1: guest = kubelet's CI reservation; capped one GiB higher,
        # throttled only in the last 256 MiB, and the first OOM victim on
        # every slot unit.
        assert enabled.microvm.vms.${slot}.config.config.microvm.mem == memory * 1024;
        assert enabled.services.imperium.forgejoEphemeral.nodeMemory == memory;
        assert lib.all (unit: oom enabled unit == 1000) slotUnits;
        # N1: MemoryHigh only throttles the overhead above the guest.
        assert (sliceOf enabled "forgejo-ephemeral").MemoryHigh == "${toString (memory * 1024 + 768)}M";
        assert (sliceOf enabled "forgejo-ephemeral").MemoryMax == "${toString (memory + 1)}G";
        # M5: images on the second NVMe, never on the etcd root device.
        assert
          enabled.microvm.stateDir == "/mnt/storage/microvms"
          && staged.microvm.stateDir == "/var/lib/microvms";
        assert
          enabled.systemd.services."install-microvm-${slot}".unitConfig.AssertPathIsMountPoint
          == "/mnt/storage";
        assert
          enabled.fileSystems."/mnt/storage".fsType == "ext4"
          && enabled.fileSystems."/".device != enabled.fileSystems."/mnt/storage".device;
        # N5: 100 GiB above the images for Garage and swap on that disk.
        # The /var share is the large class's (HOM-57), read from the
        # slot's class value, never pinned here.
        assert
          let
            nodeInternal = enabled.services.imperium.forgejoEphemeral.internal;
          in
          nodeInternal.slotctlSlots.${slot}.min_free_bytes
          == (150 + nodeInternal.slots.${slot}.varGiB + 10 + 100) * 1024 * 1024 * 1024;
        # N2: the returning timer never catches up on a stale stamp.
        assert lib.all (cfg: !cfg.nix.gc.persistent && !cfg.systemd.timers.nix-gc.timerConfig.Persistent) [
          staged
          enabled
        ];
        # H1: dangling RKE2 store links are cleaned whenever the automatic
        # GC runs, slot on or off, never touching rke2.
        assert hasCleanup staged && hasCleanup enabled;
        assert !(lib.hasInfix "rke2-server" cleanupScript) && !(lib.hasInfix "systemctl" cleanupScript);
        assert lib.all (dir: lib.hasInfix "$rke2/${dir}" cleanupScript) [
          "server/manifests"
          "server/static/charts"
          "agent/images"
          "agent/etc/containerd"
        ];
        {
          inherit enrollment;
          inherit (rke2 enabled)
            units
            registries
            kernel
            flags
            ;
          gc = map gc [
            staged
            enabled
          ];
          uplink = map uplinkFile [
            staged
            enabled
          ];
          toplevels = map (cfg: cfg.system.build.toplevel.drvPath) [
            staged
            enabled
          ];
        };
      dispatcher =
        assert clean dispatcher;
        assert lib.all (kind: lib.hasInfix (addr kind) matcher) [
          ""
          "-trusted"
        ];
        assert uses internal.poolsFile "ryza-eph-1" && uses internal.largePoolsFile slot;
        assert lib.all
          (
            name:
            stdPools.${name}.labels == [ "nix" ]
            &&
              largePools.${name}.labels == [
                "nix"
                "nix-machines"
                "nix-kvm"
              ]
          )
          [
            "ugalabugala"
            "noosphere-user"
          ];
        assert
          stdPools.noosphere-org.labels == [ "nix" ]
          &&
            largePools.noosphere-org.labels == [
              "nix"
              "nix-kvm"
            ];
        assert
          lib.mapAttrs (_: pool: removeAttrs pool [ "labels" ]) stdPools
          == lib.mapAttrs (_: pool: removeAttrs pool [ "labels" ]) largePools;
        assert largePools.ugalabugala.trust.repos."1".schedules;
        assert largePools.ugalabugala.trust.repos."9".schedules;
        {
          labels = {
            std = lib.mapAttrs (_: pool: pool.labels) stdPools;
            large = lib.mapAttrs (_: pool: pool.labels) largePools;
          };
        };
      gates =
        assert clean ack && clean stagedWithoutTrust;
        assert lib.all (refuses "${node}'s large slot requires") [
          refused
          refusedOnDispatcher
          noEgress
        ];
        assert refuses "${node} large slots require the remote Ryza takeover fleet" noTakeover;
        assert refuses "a node slot's memory is services.imperium.forgejoEphemeral.nodeMemory" resized;
        {
          inherit slot;
        };
    };

  phalanxCutover =
    let
      slot = "phalanx-eph-1";
      phalanxData =
        phalanxArgs:
        import ../rites/_ci-slots.nix {
          phalanx = phalanxArgs;
        };
      phalanxEval =
        machine: d: extraModules:
        (self.nixosConfigurations.${machine}.extendModules {
          specialArgs = {
            ciDispatcher = d.dispatcher;
            ciSlots = d.hosts;
            ciNodes = d.nodes;
            ciMachinesWorkflow = pr11;
          };
          modules = extraModules;
        }).config;
      dOn = phalanxData {
        slotsEnabled = true;
        trustedEgress = true;
      };
      dNoEgress = phalanxData {
        slotsEnabled = true;
        trustedEgress = false;
      };
      dNoTrustedOnly = dOn // {
        hosts = lib.recursiveUpdate dOn.hosts {
          phalanx.slots.${slot}.trustedOnly = false;
        };
      };
      dNoTrustedOnlyLarge = dOn // {
        hosts = lib.recursiveUpdate dOn.hosts {
          phalanx.slots.${slot} = {
            class = "large";
            trustedOnly = false;
          };
        };
      };
      dNoTrust = dOn // {
        dispatcher = dOn.dispatcher // {
          trustedJobs = false;
          untrustedTakeover = true;
        };
      };
      dNoTakeover = dOn // {
        dispatcher = dOn.dispatcher // {
          takeover = false;
        };
      };
      enabled = phalanxEval "phalanx" dOn [ ];
      dispatcher = phalanxEval "cerberus" dOn [ ];
      # Run non-networkd and non-phalanx workstation checks on lightweight server
      # configs (ryza/cerberus), and run the workstation trustedOnly / trustedEgress
      # refusal checks directly on the enabled phalanx cutover config as well.
      nonNetworkd = phalanxEval "ryza" dOn [ { networking.useNetworkd = lib.mkForce false; } ];
      ryzaTrustedOnly =
        d:
        phalanxEval "ryza" (
          d
          // {
            hosts = lib.recursiveUpdate d.hosts {
              ryza.slots.ryza-eph-1 = {
                class = "workstation";
                trustedOnly = true;
              };
            };
          }
        ) [ ];
      refusedNoEgressHost = ryzaTrustedOnly (
        dOn // { hosts = lib.recursiveUpdate dOn.hosts { ryza.egress.trusted = null; }; }
      );
      refusedNoEgressPhalanx = phalanxEval "phalanx" dNoEgress [ ];
      refusedNoEgressDisp = phalanxEval "cerberus" dNoEgress [ ];
      refusedNoTrustHost = ryzaTrustedOnly dNoTrust;
      refusedNoTrustDisp = phalanxEval "cerberus" dNoTrust [ ];
      refusedNoTakeover = ryzaTrustedOnly dNoTakeover;
      refusedNoTakeoverDisp = phalanxEval "cerberus" dNoTakeover [ ];
      # Dropping trustedOnly = true from a workstation / phalanx slot must fail eval on both sides.
      refusedNoTrustedOnlyPhalanx = phalanxEval "phalanx" dNoTrustedOnly [ ];
      refusedNoTrustedOnlyDisp = phalanxEval "cerberus" dNoTrustedOnly [ ];
      refusedNoTrustedOnlyPhalanxLarge = phalanxEval "cerberus" dNoTrustedOnlyLarge [ ];
      refusedNoTrustedOnlyHost = phalanxEval "ryza" (
        dOn
        // {
          hosts = lib.recursiveUpdate dOn.hosts {
            ryza.slots.ryza-eph-1 = {
              class = "workstation";
              trustedOnly = false;
            };
          };
        }
      ) [ ];
      workstationSlotMsg = "workstation slot ${slot} on phalanx must set trustedOnly = true and requires trustedJobs and egress.trusted";
      workstationHostMsg = "workstation slots on phalanx must set trustedOnly = true and require trustedJobs and egress.trusted";
      toplevelFails = cfg: !(builtins.tryEval cfg.system.build.toplevel.drvPath).success;
      slice = sliceOf enabled "forgejo-ephemeral";
      vmUnit = enabled.systemd.services."microvm@${slot}";
      guardUnit = enabled.systemd.services.forgejo-ephemeral-firewall;
      snatUnit = enabled.systemd.services.forgejo-ephemeral-snat;
      resumeUnit = enabled.systemd.services.forgejo-ephemeral-snat-resume;
      inhibitUnit = enabled.systemd.services."forgejo-ephemeral-sleep-inhibit@${slot}";
      guestCfg = enabled.microvm.vms.${slot}.config.config;
      internal = enabled.services.imperium.forgejoEphemeral.internal;
      dispInternal = dispatcher.services.imperium.forgejoEphemeral.internal;
      trustedPools = builtins.fromJSON dispInternal.trustedLargePoolsFile.text;
      dispExec =
        dispatcher.systemd.services."forgejo-ephemeral-dispatcher@${slot}".serviceConfig.ExecStart;
      s3Host = "${self.lib.sccacheCiKey.endpointPrefix}.${dispatcher.noosphere.domain}";
      oomUnits = [
        "microvm@${slot}"
        "microvm-virtiofsd@${slot}"
        "microvm-tap-interfaces@${slot}"
        "microvm-pci-devices@${slot}"
        "microvm-set-booted@${slot}"
        "install-microvm-${slot}"
        "forgejo-ephemeral-firewall"
        "forgejo-ephemeral-trusted-egress@${slot}"
        "forgejo-ephemeral-trusted-egress-cleanup@${slot}"
        "forgejo-ephemeral-sleep-inhibit@${slot}"
        "forgejo-ephemeral-snat"
        "forgejo-ephemeral-snat-resume"
      ];

    in
    {
      host =
        # Live default stays gated off on both phalanx and cerberus.
        assert !self.nixosConfigurations.phalanx.config.services.imperium.forgejoEphemeral.enable;
        assert !self.nixosConfigurations.phalanx.config.microvm.host.enable;
        assert clean enabled;
        # Slice and OOM sizing: 16 vCPU, 32 GiB guest -> 33G Max, 33536M High, no io.max cap.
        assert slice.CPUQuota == "1600%";
        assert slice.MemoryMax == "33G";
        assert slice.MemoryHigh == "33536M";
        assert slice.MemorySwapMax == 0;
        assert slice.IOWeight == 20;
        assert !(slice ? IOWriteBandwidthMax);
        assert lib.all (
          u: (enabled.systemd.services.${u}.serviceConfig.OOMScoreAdjust or null) == 1000
        ) oomUnits;
        # Guest specs: 16 vCPU, 32 GiB, max-jobs=1, cores=16, buffered btrfs images (direct=false), workstation class.
        assert guestCfg.microvm.vcpu == 16 && guestCfg.microvm.mem == 32 * 1024;
        assert guestCfg.nix.settings.max-jobs == 1 && guestCfg.nix.settings.cores == 16;
        assert lib.all (vol: !(vol.direct or false)) guestCfg.microvm.volumes;
        assert internal.slots.${slot}.varGiB == 60 && internal.slots.${slot}.netMBps == 30;
        assert internal.slots.${slot}.runnerMinutes == 360 && internal.slots.${slot}.writeMBps == null;
        # slotctl config: 320 GiB free-space floor, pause_file, trusted_egress, deliver.
        assert internal.slotctlSlots.${slot}.min_free_bytes == 320 * 1024 * 1024 * 1024;
        assert internal.slotctlSlots.${slot}.pause_file == "/run/forgejo-ephemeral-pause/paused";
        assert internal.slotctlSlots.${slot}.trusted_egress && internal.slotctlSlots.${slot}.deliver;
        assert lib.elem "d /run/forgejo-ephemeral-pause 0770 root wheel - -" enabled.systemd.tmpfiles.rules;
        # Host isolation: QEMU hides host secrets and libvirt; guard binds to dummy SNAT without mangle chains.
        assert lib.all (p: lib.elem p vmUnit.serviceConfig.InaccessiblePaths) [
          "-/run/secrets"
          "-/run/secrets.d"
          "-/var/lib/sops-nix"
          "-/var/lib/libvirt"
        ];
        assert !(lib.elem "+${internal.slots.${slot}.ioPreflight}" vmUnit.serviceConfig.ExecStartPre);
        assert lib.any (lib.hasInfix "egress-address-preflight") vmUnit.serviceConfig.ExecStartPre;
        assert lib.any (lib.hasInfix "trusted-egress-preflight") vmUnit.serviceConfig.ExecStartPre;
        assert guardUnit.bindsTo == [ "forgejo-ephemeral-snat.service" ];
        assert !(lib.hasInfix "apply iptables mangle" guardUnit.script);
        # Dummy SNAT, post-resume gratuitous ARP, and idle-sleep inhibitor.
        assert lib.hasInfix self.lib.lan.phalanx-eph snatUnit.script;
        assert lib.hasInfix self.lib.lan.phalanx-eph-trusted snatUnit.script;
        assert lib.hasInfix "enp6s0" snatUnit.script && lib.hasInfix "dummy-ci-snat" snatUnit.script;
        assert lib.elem "post-resume.target" resumeUnit.wantedBy;
        assert lib.hasInfix "arping" resumeUnit.script;
        assert inhibitUnit.bindsTo == [ "microvm@${slot}.service" ];
        assert lib.elem "forgejo-ephemeral-sleep-inhibit@${slot}.service" vmUnit.wants;
        assert lib.hasInfix "systemd-inhibit" inhibitUnit.serviceConfig.ExecStart;
        assert lib.hasInfix "--what=sleep --mode=block" inhibitUnit.serviceConfig.ExecStart;
        # NetworkManager unmanaged + networkd unmanaged + non-networkd tap-up IP fallback.
        assert enabled.systemd.network.networks."10-dummy-ci-snat".linkConfig.Unmanaged;
        assert lib.all (p: lib.elem p enabled.networking.networkmanager.unmanaged) [
          "interface-name:vm-eph-*"
          "interface-name:dummy-ci-snat"
        ];
        {
          inherit slot;
        };
      dispatcher =
        assert
          !(
            self.nixosConfigurations.cerberus.config.systemd.services ? "forgejo-ephemeral-dispatcher@${slot}"
          );
        assert clean dispatcher;
        # Dispatcher & Caddy guard on cerberus.
        assert lib.all (flag: lib.hasInfix flag (builtins.unsafeDiscardStringContext dispExec)) [
          "--trusted-jobs"
          "--trusted-egress"
          "--trusted-only"
          "--allow-offline"
          "--pools ${builtins.unsafeDiscardStringContext (toString dispInternal.trustedLargePoolsFile)}"
        ];
        assert
          builtins.attrNames trustedPools == [
            "noosphere-user"
            "ugalabugala"
          ];
        assert lib.all
          (
            name:
            trustedPools.${name}.labels == [
              "nix"
              "nix-machines"
              "nix-kvm"
            ]
          )
          [
            "ugalabugala"
            "noosphere-user"
          ];
        assert lib.hasInfix self.lib.lan.phalanx-eph dispatcher.services.caddy.extraConfig;
        assert lib.hasInfix self.lib.lan.phalanx-eph-trusted dispatcher.services.caddy.extraConfig;
        assert lib.hasInfix self.lib.lan.phalanx-eph-trusted
          dispatcher.services.caddy.virtualHosts.${s3Host}.extraConfig;
        {
          slot = slot;
          pools = builtins.attrNames trustedPools;
          untrusted = self.lib.lan.phalanx-eph;
          trusted = self.lib.lan.phalanx-eph-trusted;
        };
      host-gates =
        assert lib.all (refuses "require trustedJobs and egress.trusted") [
          refusedNoEgressHost
          refusedNoTrustHost
        ];
        assert refuses "workstation slot ryza-eph-1 on ryza requires the remote takeover fleet"
          refusedNoTakeover;
        # Negative cases on the enabled phalanx cutover config itself:
        # flipping trustedOnly = false or dropping trusted egress must fail
        # evaluation with the workstation assertion on both phalanx and cerberus.
        assert lib.all
          (cfg: refuses workstationSlotMsg cfg && refuses workstationHostMsg cfg && toplevelFails cfg)
          [
            refusedNoTrustedOnlyPhalanx
            refusedNoEgressPhalanx
          ];
        assert refuses
          "workstation slot ryza-eph-1 on ryza must set trustedOnly = true and requires trustedJobs and egress.trusted"
          refusedNoTrustedOnlyHost;
        assert refuses
          "workstation slots on ryza must set trustedOnly = true and require trustedJobs and egress.trusted"
          refusedNoTrustedOnlyHost;
        assert toplevelFails refusedNoTrustedOnlyHost;
        assert lib.hasInfix "addr replace 10.99.2.1/24 dev vm-eph-1"
          nonNetworkd.microvm.vms.ryza-eph-1.config.config.microvm.binScripts.tap-up;
        {
          inherit slot;
        };
      dispatcher-gates =
        assert lib.all (refuses "requires trustedJobs and egress.trusted") [
          refusedNoEgressDisp
          refusedNoTrustDisp
        ];
        assert refuses "workstation slot ${slot} on phalanx requires the remote takeover fleet"
          refusedNoTakeoverDisp;
        assert lib.all
          (
            cfg:
            let
              matches = builtins.filter (lib.hasInfix workstationSlotMsg) (failures cfg);
            in
            builtins.length matches == 2 && toplevelFails cfg
          )
          [
            refusedNoTrustedOnlyDisp
            refusedNoEgressDisp
            refusedNoTrustedOnlyPhalanxLarge
          ];
        {
          inherit slot;
        };
    };

  prefix = "forgejo-ephemeral-takeover-";
  names = lib.mapAttrs' (name: value: lib.nameValuePair (prefix + name) (check name value));
in
names {
  ryza-off-and-gates =
    # Gate off: still no guest or CI credential on Ryza (HOM-32 PR 14).
    assert
      let
        before = eval "ryza" off.dispatcher off.hosts null [ ];
      in
      clean before
      && builtins.attrNames before.microvm.vms == [ "ryza-eph-1" ]
      && guestUnits before == [ ]
      && hasCiVar before == [ ];
    assert clean (ackEval "ryza");
    assert trustGates "ryza";
    # Other preconditions.
    assert refuses "needs the remote dispatcher" (
      eval "ryza" (ack.dispatcher // { remote = false; }) ack.hosts pr11 [ ]
    );
    {
      takeover = false;
    };

  ryza-two =
    # The live shape: trust and trusted egress on, PR 11.
    assert ryzaOk sc [
      "ryza-eph-1"
      "ryza-eph-2"
    ];
    assert !on.dispatcher.protectStdSlots;
    assert lib.all (
      s:
      s.oom == [
        null
        null
        null
        null
      ]
      && s.high == null
      && s.MemoryMax == "${toString (s.memory + 1)}G"
    ) (ryzaProtection sc);
    # Ryza's free-space floor is unchanged (std overlay + /var + 10 GiB);
    # the /var share is the std class's (HOM-57), not inventory data.
    assert lib.all
      (
        spec:
        let
          scInternal = sc.services.imperium.forgejoEphemeral.internal;
        in
        scInternal.slotctlSlots.${spec}.min_free_bytes
        == (100 + scInternal.slots.${spec}.varGiB + 10) * 1024 * 1024 * 1024
      )
      [
        "ryza-eph-1"
        "ryza-eph-2"
      ];
    assert clean sc;
    {
      slots = builtins.attrNames sc.microvm.vms;
    };

  ryza-protected =
    assert ryzaOk protectedRyza [
      "ryza-eph-1"
      "ryza-eph-2"
    ];
    assert lib.all (
      s:
      s.oom == [
        1000
        1000
        1000
        1000
      ]
      && s.high == "${toString (s.memory * 1024 + 768)}M"
      && s.MemoryMax == "${toString (s.memory + 1)}G"
    ) (ryzaProtection protectedRyza);
    # Ryza keeps its SNAT addresses on its uplink: no dummy, no extra unit.
    assert
      !(protectedRyza.systemd.services ? forgejo-ephemeral-snat) && !(on.hosts.ryza.egress ? interface);
    {
      slots = builtins.attrNames protectedRyza.microvm.vms;
    };

  ryza-three =
    assert ryzaOk sc3 [
      "ryza-eph-1"
      "ryza-eph-2"
      "ryza-eph-3"
    ];
    {
      slots = builtins.attrNames sc3.microvm.vms;
    };

  fleet-dispatcher =
    # The flake reads the same file; on adds slots and the retired guests.
    assert
      import ../rites/_ci-slots.nix { } == {
        dispatcher = self.lib.ciDispatcher;
        hosts = self.lib.ciSlots;
        guard = self.lib.ciGuard;
        nodes = self.lib.ciNodes;
        inherit (self.lib) sccacheCiKey;
      };
    assert !off.dispatcher.takeover && on.dispatcher.takeover;
    assert on.dispatcher == off.dispatcher // { takeover = true; } && on.guard == off.guard;
    # Defaults: no label knob (only `nix` since PR 16), no
    # acknowledgement, two slots.
    assert !(on.dispatcher ? takeoverLabels) && !on.dispatcher.untrustedTakeover;
    assert
      builtins.attrNames on.hosts.ryza.slots == [
        "ryza-eph-1"
        "ryza-eph-2"
      ];
    assert
      builtins.attrNames threeSlots.hosts.ryza.slots == [
        "ryza-eph-1"
        "ryza-eph-2"
        "ryza-eph-3"
      ];
    assert
      lib.mapAttrs (_: spec: spec.index) threeSlots.hosts.ryza.slots == {
        ryza-eph-1 = 1;
        ryza-eph-2 = 2;
        ryza-eph-3 = 3;
      };
    assert on.hosts.ryza.slots.ryza-eph-1 == off.hosts.ryza.slots.ryza-eph-1;
    assert on.hosts.ryza.slots.ryza-eph-2.memory == 8;
    assert on.hosts.ryza.slots.ryza-eph-2.extraLabels == [ "nix-planner" ];
    assert !(on.hosts.ryza.slots.ryza-eph-1 ? extraLabels);
    assert on.hosts.ryza.slots.ryza-eph-2.vcpu == 2 && on.hosts.ryza.slots.ryza-eph-2.class == "std";
    assert on.hosts.ryza.legacyVMs == off.hosts.ryza.legacyVMs ++ retiredVMs;
    assert
      !(builtins.tryEval
        (data {
          ryzaSlots = 3;
          ryzaMemory = 27;
        }).hosts.ryza.slots
      ).success;
    assert !(builtins.tryEval (data { ryzaSlots = 4; }).hosts.ryza.slots).success;
    assert onlyNoLarge cc && cerberusShape cc [ "ryza-eph-1" "ryza-eph-2" ] [ "nix" ];
    assert
      lib.mapAttrs (_: repo: "${repo.owner}/${repo.name}") pools.ugalabugala.trust.repos == {
        "1" = "manjo/omnissiah";
        "7" = "manjo/nopresh";
        "8" = "manjo/fishing";
        "9" = "manjo/rust-app-template";
        "30" = "manjo/pilot";
        "39" = "manjo/cuda-packages";
      };
    assert
      lib.mapAttrs (_: repo: "${repo.owner}/${repo.name}") pools.noosphere-user.trust.repos == {
        "188" = "manjo/mushroom-farmer";
        "221" = "manjo/auspex";
        "234" = "manjo/logios";
      };
    assert lib.all (pool: pools.${pool}.trust.users == [ "manjo" ] && !pools.${pool}.sccache.enable) [
      "ugalabugala"
      "noosphere-user"
    ];
    assert lib.all (repo: !repo.schedules) (
      builtins.attrValues (pools.ugalabugala.trust.repos // pools.noosphere-user.trust.repos)
    );
    assert
      pools.noosphere-org.labels == [ "nix" ]
      && pools.noosphere-org.dispatch == "owner"
      && pools.noosphere-org.trust.repos == { };
    assert onlyNoLarge cc3 && cerberusShape cc3 [ "ryza-eph-1" "ryza-eph-2" "ryza-eph-3" ] [ "nix" ];
    assert onlyNoLarge (ackEval "cerberus");
    assert trustGates "cerberus";
    assert onlyNoLarge cc;
    lib.mapAttrs (_: pool: {
      inherit (pool) labels dispatch;
      trusted = builtins.attrNames pool.trust.repos;
    }) pools;

  workflow =
    # machines.yml: on a served label, missing, or in a form the check can't read, is refused.
    assert refuses "it runs on nix" (withMachines ack.dispatcher machinesYml);
    # The old aliases are no served label any more (PR 16): such a job
    # waits until Forgejo cancels it, nothing dispatches it.
    assert
      !(refuses machinesRefused (
        withMachines ack.dispatcher "jobs:\n  build:\n    runs-on: nix-vm # trial\n"
      ));
    assert refuses ".forgejo/workflows/machines.yml is missing" (withMachines ack.dispatcher null);
    assert lib.all (workflow: refuses machinesRefused (withMachines ack.dispatcher workflow)) [
      "jobs:\n  build:\n    runs-on: nix\r\n"
      "jobs:\n  build:\n    runs-on: [nix-machines]\n"
      "jobs:\n  build:\n    runs-on:\n      - nix-machines\n"
      "jobs:\n  build:\n    runs-on: >-\n      nix\n"
      "jobs:\n  build:\n    \"runs-on\": nix-machines\n"
      "jobs:\n  build:\n    'runs-on': nix-machines\n"
      "jobs:\n  build:\n    runs-on : nix\n"
      "jobs:\n  b: {runs-on: nix}\n"
      "x: &l nix\njobs:\n  build:\n    runs-on: *l\n"
      "x: &d\n  runs-on: nix\njobs:\n  build:\n    <<: *d\n"
      "jobs:\n  build:\n    \"run\\x73-on\": nix\n"
      "jobs:\n  build:\n    runs-on: \${{ matrix.label }}\n"
    ];
    # The parser accepts these forms; only the missing large slot refuses.
    assert onlyNoLarge (
      withMachines ack.dispatcher "jobs:\n  build:\n    runs-on: nix-machines # PR 11\n    steps:\n      - run: echo hello\n"
    );
    assert onlyNoLarge (withMachines ack.dispatcher "jobs:\n  build:\n    - runs-on: nix-machines\n");
    assert onlyNoLarge (
      withMachines ack.dispatcher "jobs:\r\n  build:\r\n    runs-on: nix-machines\r\n"
    );
    {
      parser = "machines.yml";
    };
}
// names (
  lib.concatMapAttrs (
    node: nodeChecks: lib.mapAttrs' (name: lib.nameValuePair (node + "-" + name)) nodeChecks
  ) (lib.genAttrs largeNodes nodeCutover)
)
// names (lib.mapAttrs' (name: lib.nameValuePair ("phalanx-" + name)) phalanxCutover)
