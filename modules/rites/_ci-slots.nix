# The nix-eph slot inventory: which machines run throwaway Forgejo CI VMs, and
# what each slot looks like. Plain data, like the network chart
# (modules/cartographa/_chart.nix), read as `self.lib.ciSlots` by the slot
# module (forgejo-runner-ephemeral.nix), by cerberus's Caddy guard
# (machines/cerberus/proxy.nix) and by the slot hosts' network config, so none
# of them evaluates another machine's configuration.
#
#   guard             machine that slot guests may reach on the LAN: their DNS
#                     resolver and the HTTPS endpoint whose Caddy limits each
#                     slot source to its allowed names
#                     (machines/<guard>/proxy.nix). It also fronts the forge,
#                     ncps, Garage S3, zot and ntfy names the guests pin.
#                     Moves with cerberus, separately from the dispatcher.
#
#   uplink            the host interface slot traffic is source-NATed out of
#   egress.interface  absent: the SNAT addresses sit on `uplink` (Ryza, by
#                     networkd). Nodes and phalanx: a routeless dummy created by
#                     forgejo-ephemeral-snat.service, so the host uplink's
#                     addresses never change.
#   allowOffline      optional bool (default false): this slot host may sleep or
#                     power off (workstation). Passes --allow-offline to the
#                     dispatcher, enables idle-sleep inhibition while a job runs,
#                     and re-announces SNAT addresses on post-resume.target.
#   pauseFile         optional absolute path on the slot host whose presence
#                     pauses new claims via slotctl observe without stopping an
#                     active job.
#   egress.untrusted  chart name (`self.lib.lan.<name>`) of the dedicated SNAT
#                     address of this host's slots. Caddy on the guard tells
#                     slot traffic apart by it, so it is never a DNS host and
#                     the router must not lease it.
#   egress.trusted    null, or the chart name of a second SNAT address that
#                     only trusted runs use, after their credentials were
#                     delivered (forgejo-ephemeral-trusted-egress@<slot>). The
#                     guard's Caddy lets it reach Garage S3, zot and
#                     ntfy besides the forges and ncps (S3 through its own guard
#                     site, for trusted sources only). null: no address,
#                     units, rule, Caddy matcher or S3 site, or extra guest pins.
#   legacyVMs         stopped microVMs whose state is still on this host. The
#                     slot units cannot see their directories, nor those of any
#                     other microVM declared on the host.
#   dispatcher       machine that serves this host's slots; defaults to the
#                    slot host. The fleet sets this when remote dispatch is enabled.
#   slots.<name>     one per throwaway VM, with globally unique names.
#     index           1, 2, ...: tap `vm-eph-<index>`, MAC
#                     02:00:00:c1:00:<index + 2, hex>, subnet
#                     10.99.<index + 1>.0/24 (10.99.0 and 10.99.1 belonged to the
#                     retired persistent CI guests and stay unused)
#     vcpu, memory    guest size, memory in GiB. A node slot leaves memory out:
#                     it is the node's forgejoEphemeral.nodeMemory
#                     (taghmata/node.nix, asserted). The host slice allows one GiB
#                     more for QEMU and virtiofsd.
#     class           std (100 GiB overlay + 20 GiB /var, 3 h runner), large
#                     (150 GiB + 60 GiB /var, 6 h), or workstation (same disk/
#                     time/network caps as large, buffered btrfs images with a
#                     100 GiB host free-space floor, no io.max cap). Both sizes
#                     are the class's (forgejo-runner-ephemeral.nix
#                     `slotClasses`), never a slot's, so "large" cannot mean a
#                     small /var (HOM-57). The overlay also holds Nix's build
#                     dir; /var the workspace, TMPDIR and CARGO_HOME.
#     nodeWriteMBps   node-only image-disk write cap in decimal MB/s (default 40).
#     guestDirtyLimits  null (default), or { backgroundBytes; bytes; } for
#                       guest background writeback and dirty page thresholds.
#     trustedOnly     optional bool (default false): pass --trusted-only to the
#                     dispatcher and serve only pools with non-empty trust.repos
#                     (requires Forgejo >= 16 run_id, trustedJobs, and
#                     egress.trusted).
#     extraLabels     optional list (default []): runner labels this one slot
#                     serves on top of whatever its class serves. Labels are
#                     otherwise per POOL and per class, never per slot
#                     (forgejo-runner-ephemeral.nix `classPoolsFile`); this is
#                     the one per-slot knob, e.g. ryza-eph-2's `nix-planner`.
#
# The takeover (HOM-32 PR 12, operator flip; docs/manual.md "Ryza takeover"): the
# arguments below. Flip them here, never per machine: dispatcher and slot
# host must agree. Fixtures import this file with their own arguments.
#   takeover          off: everything as before. On: the ugalabugala and
#                     noosphere-user pools serve `nix` for the owner's whole
#                     queue with a trust allowlist, ryza runs `ryzaSlots` std
#                     slots, and its retired `nix-vm` guests are hidden from
#                     the slots (legacyVMs). It needs trustedJobs with
#                     trusted egress, or `untrustedTakeover` (asserted).
#                     Since HOM-32 PR 16 no slot serves the old `nix-vm` and
#                     `nix-eph` aliases: a job on them waits until Forgejo
#                     cancels it after 24 h.
#   untrustedTakeover the operator's acknowledgement that, with trust or
#                     trusted egress off, pilot's master publish fails and
#                     slot-run master builds don't reach ncps.
#   ryzaSlots         2 or 3. Two std slices (ryza-eph-1 at 4 GiB, ryza-eph-2 an
#                     8 GiB planner) cap at 5 + 9 GiB plus Hermes's 6 + 2 GiB
#                     caps: 22 of Ryza's 24 GiB. Three add a 4 GiB std slice and
#                     cap at 27 GiB, so _ryza-memory.nix must specify at least
#                     28 GiB for that mode. With 3, check host memory pressure
#                     under load.
# The fleet module asserts the preconditions (forgejo-runner-ephemeral.nix).
#
# The three bare-metal nodes have independent operator gates (docs/manual.md "Large
# slots on Luna, Sol and Terra"). An unlisted node runs no CI: no slot, no SNAT
# address. Its kubelet reservation (nodeMemory) stays either way.
{
  takeover ? true,
  untrustedTakeover ? false,
  ryzaSlots ? 2,
  ryzaMemory ? import ../taghmata/_tofunix/_ryza-memory.nix,
  # PR 13 rollout (docs/manual.md "Large slots on Luna, Sol and Terra"), one node per
  # deploy: luna, sol and terra enabled (their large slots run CI).
  nodes ? {
    luna = {
      slotsEnabled = true;
      trustedEgress = true;
    };
    sol = {
      slotsEnabled = true;
      trustedEgress = true;
    };
    terra = {
      slotsEnabled = true;
      trustedEgress = true;
    };
  },
  # Workstation trusted-only slot on phalanx (docs/manual.md "Trusted-only workstation
  # slot on Phalanx"). Both forges now run Forgejo 17.0.3; the slot remains disabled.
  phalanx ? {
    slotsEnabled = false;
    trustedEgress = false;
  },
}:
let
  std = index: {
    inherit index;
    vcpu = 2;
    memory = 4;
    class = "std";
  };
  # ryza-eph-2 (HOM-215): a std-class slot with an 8 GiB guest (9 GiB slice)
  # plus the `nix-planner` label for the Machines workflow's update job. It
  # keeps `nix` so the slot still takes ordinary std jobs while not planning.
  planner =
    index:
    (std index)
    // {
      memory = 8;
      extraLabels = [ "nix-planner" ];
    };
  nodeNames = [
    "luna"
    "sol"
    "terra"
  ];
  nodeState =
    {
      slotsEnabled ? false,
      trustedEgress ? false,
      untrustedTakeover ? false,
    }:
    {
      inherit slotsEnabled trustedEgress untrustedTakeover;
    };
  nodeStates =
    assert builtins.all (name: builtins.elem name nodeNames) (builtins.attrNames nodes);
    builtins.listToAttrs (
      map (name: {
        inherit name;
        value = nodeState (nodes.${name} or { });
      }) nodeNames
    );
  slotOverrides.terra-eph-1 = {
    nodeWriteMBps = 120;
    guestDirtyLimits = {
      backgroundBytes = 67108864;
      bytes = 268435456;
    };
  };
  nodeHosts =
    builtins.mapAttrs
      (name: state: {
        uplink = "enp1s0";
        egress.interface = "dummy-ci-snat";
        egress.untrusted = "${name}-eph";
        egress.trusted = if state.trustedEgress then "${name}-eph-trusted" else null;
        slots."${name}-eph-1" = {
          index = 1;
          vcpu = 2;
          class = "large";
          # memory: the CI share kubelet already reserves (nodeMemory).
        }
        // (slotOverrides."${name}-eph-1" or { });
      })
      (
        builtins.removeAttrs nodeStates (
          builtins.filter (name: !nodeStates.${name}.slotsEnabled) (builtins.attrNames nodeStates)
        )
      );
  phalanxState =
    (
      {
        slotsEnabled ? false,
        trustedEgress ? false,
      }:
      {
        inherit slotsEnabled trustedEgress;
      }
    )
      phalanx;
  phalanxHost =
    if !phalanxState.slotsEnabled then
      { }
    else
      {
        phalanx = {
          uplink = "enp6s0";
          egress = {
            interface = "dummy-ci-snat";
            untrusted = "phalanx-eph";
            trusted = if phalanxState.trustedEgress then "phalanx-eph-trusted" else null;
          };
          allowOffline = true;
          pauseFile = "/run/forgejo-ephemeral-pause/paused";
          slots.phalanx-eph-1 = {
            index = 1;
            vcpu = 16;
            memory = 32;
            class = "workstation";
            trustedOnly = true;
          };
        };
      };
in
{
  nodes = nodeStates;
  dispatcher = {
    # Prepare new PATs and a slotctl key before deploying this as true.
    remote = true;
    host = "cerberus";
    # Separate operator opt-in; applies to the dispatcher and its slots.
    trustedJobs = true;
    # Flip on Ryza before rolling out node slots (which always use this policy).
    # Off at merge to preserve the live Ryza service and slice definitions.
    protectStdSlots = true;
    # Provision the shared Garage key only with the remote dispatcher.
    sccacheCi = true;
    # Separate gate for the read-only sccache-ci key (HOM-65 step 3).
    sccacheCiRo = false;
    inherit takeover untrustedTakeover;
    # Std uses `nix` (or the pilot's labels); large slots replace
    # the user pool labels without changing scope, claim or credential IDs.
    # `nix-kvm`: a node slot runs on bare metal, so a NixOS VM test inside it
    # is one nesting level down; on Ryza (itself a VM on pve2) it is two, and
    # rust-app-template's api-module-vm test timed out there twice (HOM-67).
    largeLabels = {
      ugalabugala = [
        "nix"
        "nix-machines"
        "nix-kvm"
      ];
      noosphere-user = [
        "nix"
        "nix-machines"
        "nix-kvm"
      ];
      # nopresh's ci-vm. No `nix-machines`: that is for this fleet's builds.
      noosphere-org = [
        "nix"
        "nix-kvm"
      ];
    };
  };
  sccacheCiKey = rec {
    generatorName = "sccache-ci-garage-key";
    importSecret = "sccache-ci-s3-import";
    roGeneratorName = "sccache-ci-ro-garage-key";
    roImportSecret = "sccache-ci-ro-s3-import";
    bucket = "sccache-ci";
    region = "main";
    endpointPrefix = "s3.${region}.garage";
  };
  guard = "cerberus";
  hosts =
    nodeHosts
    // phalanxHost
    // {
      ryza = {
        uplink = "ens18";
        egress.untrusted = "ryza-eph";
        # Trusted runs SNAT to .240 (docs/manual.md "Trusted slot egress").
        egress.trusted = "ryza-eph-trusted";
        # The pre-HOM-29 single guest; its images may still be on disk. After
        # the takeover also the two retired `nix-vm` guests, until their state
        # is removed by hand (docs/manual.md "Ryza takeover").
        legacyVMs = [
          "ryza-ci"
        ]
        ++ (
          if takeover then
            [
              "ryza-ci-ugalabugala"
              "ryza-ci-noosphere"
            ]
          else
            [ ]
        );
        # After takeover the CI slices plus Hermes cap at 22 GiB for two
        # slots (5 GiB for ryza-eph-1, 9 GiB for the 8 GiB planner), leaving
        # a nominal 2 GiB on the 24 GiB VM for the kernel, Blocky, tor,
        # nix-daemon and sshd. Three add another 5 GiB slice and cap at
        # 27 GiB, requiring at least 28 GiB. Caps, not reservations: the
        # guests balloon.
        slots = {
          ryza-eph-1 = std 1;
        }
        // (
          if !takeover then
            { }
          else if ryzaSlots == 2 then
            { ryza-eph-2 = planner 2; }
          else if ryzaSlots == 3 then
            assert
              ryzaMemory >= 28
              || throw "3 CI slots on Ryza require at least 28 GiB of VM RAM (two std slices plus the 8 GiB planner slice and Hermes cap at 27 GiB); set ryzaSlots = 2 or raise Ryza's RAM in _ryza-memory.nix.";
            {
              ryza-eph-2 = planner 2;
              ryza-eph-3 = std 3;
            }
          else
            throw "_ci-slots.nix: ryzaSlots must be 2 or 3."
        );
      };
    };
}
