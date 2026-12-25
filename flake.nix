{
  inputs = {
    nixpkgs-unstable.url = "github:nixos/nixpkgs?ref=nixos-unstable";

    nixpkgs-stable.url = "github:nixos/nixpkgs?ref=nixos-26.05";

    # devenv 2.4.0 doesn't build on nixpkgs cdaea04 (its Nix fork's
    # git-utils.cc no longer compiles against nixpkgs' libgit2; still so on
    # master, 2026-12-25). This is the last nixpkgs where it builds, and its
    # devenv is on cache.nixos.org. Only overlays.devenv-pin reads it, and the
    # rev in the URL keeps `nix flake update` from moving it. Drop the input and
    # the overlay once nixpkgs' devenv builds again.
    nixpkgs-devenv.url = "github:nixos/nixpkgs/23bf3288d87fd6d46b0f2ef6e7050b770839f5d6";

    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    lanzaboote = {
      url = "github:nix-community/lanzaboote/v1.1.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-jetbrains-plugins.url = "github:nix-community/nix-jetbrains-plugins";

    # clan-core builds on our nixpkgs (HOM-217, owner choice 2026-12-20): the
    # machines already do, and this keeps clan's own tools (the CLI, the vars
    # generators' environment) on the same nixpkgs instead of clan-core's pin.
    # The docs' other option, nixpkgs.follows = "clan-core/nixpkgs", would hand
    # the fleet's nixpkgs to clan-core's lock. The rest dedupes the lock.
    clan-core = {
      url = "https://git.clan.lol/clan/clan-core/archive/main.tar.gz";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
      inputs.treefmt-nix.follows = "treefmt-nix";
      inputs.nix-darwin.follows = "nix-darwin";
    };

    nixpkgs.follows = "nixpkgs-unstable";

    flake-parts.url = "github:hercules-ci/flake-parts";
    flake-parts.inputs.nixpkgs-lib.follows = "nixpkgs";

    nix-flatpak.url = "github:gmodena/nix-flatpak?ref=latest";

    impermanence.url = "github:nix-community/impermanence";

    import-tree.url = "github:vic/import-tree";
    treefmt-nix.url = "github:numtide/treefmt-nix";

    # Terminal UI for SABnzbd; its home-manager module is enabled for apetrovic
    # in modules/users/apetrovic/_home-configuration.nix.
    sabnzbd-tui = {
      url = "git+https://forge.noosphere.uk/manjo/sabnzbd-tui";
      inputs.nixpkgs.follows = "nixpkgs";
      # naersk brought its own nixpkgs: a second nixpkgs evaluated for one
      # TUI, and the stdenv.isLinux/isDarwin deprecation warnings on every
      # phalanx deploy came from it and its old rust-overlay/fenix pins.
      inputs.naersk.inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
      inputs.treefmt-nix.follows = "treefmt-nix";
    };
    omnishell = {
      url = "github:apetrovic6/omnishell";
      # url = "path:/home/apetrovic/clan/omnishell";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    magos = {
      url = "github:apetrovic6/magos";
      # url = "path:/home/apetrovic/clan/magos";
      inputs.nixpkgs.follows = "nixpkgs";
      # magos.nixosModules.nixarchy imports nixarchy's NixOS module, which
      # imports these three itself. Each must be the very store path this
      # flake already imports, or every option they declare is declared twice
      # and the machine stops evaluating. sops-nix follows clan-core's so clan
      # stays authoritative over secrets.
      inputs.nixarchy.inputs = {
        home-manager.follows = "home-manager";
        nix-flatpak.follows = "nix-flatpak";
        sops-nix.follows = "clan-core/sops-nix";
        microvm.follows = "microvm";
      };
      inputs.nautili.follows = "nautili";
    };

    # Nautili (DevZero's opencode fork), for magos's nautili packages. magos
    # pins it as git+ssh, which needs an SSH key, so CI (no key, and it must
    # not get one) could not build the workstations (HOM-46). Everything
    # about it is public: this repository, the CLI from registry.npmjs.org
    # and the desktop app from releases.nautili.ai. So the github: tarball
    # fetches anonymously, in CI and anywhere else, at the same narHash as
    # the git+ssh checkout.
    #
    # The one trap: GitHub answers 403 when a request to the DevZero
    # enterprise's repositories carries a fine-grained PAT that lives longer
    # than 366 days, even though the repository is public. That is the 403
    # magos's comment blames on "the work org rejects personal access
    # tokens". Nix sends the workstations' github-token
    # (modules/rites/github-token.nix) with every github.com fetch, so that
    # token must have an expiry within 366 days.
    nautili = {
      url = "github:devzero-inc/nautili-harness-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixvirt = {
      url = "https://flakehub.com/f/AshleyYakeley/NixVirt/*.tar.gz";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # MicroVMs for isolated workloads (CI runners on ryza first). nixarchy
    # brings its own copy through magos; it follows this one below, so there
    # is a single pin.
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixidy = {
      url = "github:arnarg/nixidy";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixhelm = {
      url = "github:nix-community/nixhelm";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    tofunix = {
      # url = "/home/apetrovic/clan/tofunix?dir=lib";
      url = "gitlab:TECHNOFAB/tofunix?dir=lib";
    };

    synology-provider = {
      # Our soft fork (HOM-199): upstream main plus the `omni` stack. Pinned by rev;
      # bump with `nix flake update synology-provider` after reviewing the stack.
      url = "git+https://forge.ugalabugala.org/manjo/terraform-provider-synology?ref=omni&rev=a81614fd756c617eaa70f32e3b875a0c355967da";
      flake = false;
    };

    nixos-hardware.url = "github:NixOS/nixos-hardware/master";

    nixos-rocksmith = {
      url = "github:re1n0/nixos-rocksmith/release";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    steam-config-nix = {
      url = "github:different-name/steam-config-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # SoundCraft + the other 11 ArtCraft apps. Upstream (storytold) is
    # pre-alpha and cuts releases daily, and this tracks its default branch:
    # the Machines cron (.forgejo/workflows/machines.yml) bumps it along with
    # every other input every three days, so a bad day upstream shows up as a
    # red gaming build there rather than as a surprise at deploy time. Pin it
    # to a tag (`?ref=vX.Y.Z`) if a build breaks and you want a known-good set
    # until upstream recovers.
    nix-craftapps = {
      url = "github:olafkfreund/nix-craftapps";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Named nix-darwin on purpose: clan-core builds darwin machines with
    # `inputs.nix-darwin or <its own>`, so under any other name genetor quietly
    # used clan-core's pin (HOM-217).
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-homebrew = {
      url = "github:zhaofengli/nix-homebrew";
      inputs.brew-src.follows = "brew-src";
    };

    # brew itself, overriding nix-homebrew's pin. It must be at least as new
    # as the homebrew-core tap below: when core adopts new bottle DSL (e.g.
    # `manifest_sha256`, 2026-11-20, needs brew >= 7.0.15) an older brew
    # reports every formula as unreadable and `brew bundle` fails activation.
    # Bump this tag whenever homebrew-core is updated.
    brew-src = {
      url = "github:Homebrew/brew/7.0.15";
      flake = false;
    };

    # Optional: Declarative tap management
    homebrew-core = {
      url = "github:homebrew/homebrew-core";
      flake = false;
    };

    homebrew-quickemu = {
      url = "github:quickemu-project/homebrew-quickemu";
      flake = false;
    };

    homebrew-cask = {
      url = "github:homebrew/homebrew-cask";
      flake = false;
    };

    rustfs = {
      url = "github:rustfs/rustfs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # MCP server giving coding agents real NixOS data -- packages, options,
    # home-manager, nix-darwin, nixvim, nixarchy -- from search.nixos.org and
    # the official docs, instead of inventing attribute names. A fork of
    # utensils/mcp-nixos.
    #
    # Stays here rather than moving to magos with the Omarchy desktop: this is
    # agent tooling, wired into programs.mcp.servers for both Claude Code and
    # pi, and has nothing to do with the session.
    #
    # A real flake, not `flake = false`: it carries its own fastmcp 4 stack
    # (nixpkgs still has 3.x, and its overlays.default would move fastmcp
    # set-wide and break other consumers of `mcp`). Taking
    # packages.<system>.mcp-nixarchy keeps that contained to this one package.
    mcp-nixarchy = {
      url = "github:olafkfreund/mcp-nixarchy";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # The workstations' CUDA builds (llama.cpp, the Strata engine), one set per
    # GPU generation, built in that repository's CI and served from ncps
    # (modules/rites/cuda.nix). It also owns the Strata release pin
    # (lib.strataSrc): bump Strata there.
    #
    # NO `inputs.nixpkgs.follows`, deliberately: its own pinned nixpkgs is what
    # keeps omnissiah's lock updates from rebuilding CUDA. The Machines cron
    # never moves it either (machines.yml SKIP); after its CI is green there,
    # run `nix flake update cuda-packages` here.
    cuda-packages.url = "git+https://forge.ugalabugala.org/manjo/cuda-packages";

    pilot = {
      url = "git+https://forge.ugalabugala.org/manjo/pilot";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # nixkube (HOM-229): a Nix store in pods, through a CSI volume. Only
    # `packages.nixkube-manifest` reads it, to vendor the render that
    # apps/enginarium/nixkube commits; nothing else evaluates it.
    #
    # A commit of upstream's `tested` branch, pinned in the URL so that
    # `nix flake update` (the Machines cron) cannot move it. There is no usable
    # release: v0.4.3 predates the rename. To bump, read the changelog's "Not
    # released" section first (it lists manual steps), change the rev, then
    # `nix run .#nixkube-vendor`. docs/manual.md "nixkube (HOM-229)".
    #
    # Not a flake: its default.nix takes every source from the nixidae monorepo
    # that its own flake.lock pins, and its flake.nix exposes no manifest.
    nixkube = {
      url = "github:nixidae/nixkube/ebc0d97ca459e1b46dc09b6ed1dab9c01eff3107";
      flake = false;
    };
  };

  outputs =
    inputs@{
      flake-parts,
      import-tree,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      # Exposes the flake-parts options as the `debug` output, for nixd
      # (modules/manufactorum/_nixd.nix). Only evaluated when read.
      debug = true;

      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      imports = [
        inputs.clan-core.flakeModules.default
        inputs.treefmt-nix.flakeModule
        (import-tree ./modules)
        (import-tree ./overlays)
      ];

      noosphere = import ./modules/cartographa/_noosphere-values.nix;

      # https://docs.clan.lol/guides/flake-parts
      #
      # No clan.pkgsForSystem: clan-core applies it only to the vars-generator
      # builds, never to the machines (HOM-217). Each machine sets its own
      # nixpkgs.config: workstation-host (unfree, the MSVC licence for
      # PipeASIO), rocksmith, cerberus, phalanx, genetor.
      clan.imports = [ ./clan.nix ];
    };
}
