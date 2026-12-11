# What nixd (the Nix language server) completes, documents on hover and jumps
# to in this repository: nixpkgs, and the NixOS, Home Manager and flake-parts
# options, ours included (services.imperium.*, noosphere.*, magos.*).
#
# Editors load it from the repository root, where they start nixd:
#   (import ./modules/manufactorum/_nixd.nix {}).options.nixos
# .helix/languages.toml does that for helix; docs/manual.md "Editor: nixd" has the
# rest. The `_` prefix keeps import-tree from reading it as a flake module.
#
# NixOS options are the union of every machine's. A module declares its
# options only where it is imported (hermes on ryza, strata on phalanx and
# enginseer, ...), and importing every module into one machine does not
# evaluate: their config collides. Merging the option trees of all machines
# takes about 4 s and 850 MB on first use, once per nixd start.
{
  flake ? builtins.getFlake (toString ../..),
}:
let
  inherit (flake.inputs.nixpkgs) lib;
  machines = builtins.attrValues flake.nixosConfigurations;
  merge = builtins.foldl' (lib.recursiveUpdateUntil (
    _: l: r:
    lib.isOption l || lib.isOption r
  )) { };

  # getFlake evaluates a copy of the repository in the store, so declarations
  # would send go-to-definition to a read-only file there. Point ours back at
  # this checkout. Options inside submodules (profiles.<name>.*) are read by
  # nixd from the type and keep their store paths; inputs (magos) live in the
  # store anyway.
  local = lib.replaceStrings [ flake.outPath ] [ (toString ../..) ];
  relocate = lib.mapAttrsRecursiveCond (attrs: !lib.isOption attrs) (
    _: opt:
    if lib.isOption opt then
      opt
      // {
        declarations = map (decl: local (toString decl)) (opt.declarations or [ ]);
        declarationPositions = map (pos: pos // { file = local (toString pos.file); }) (
          opt.declarationPositions or [ ]
        );
      }
    else
      opt
  );

  # Home Manager runs inside NixOS here; there is no homeConfigurations
  # output. A user's own imports (magos.homeModules.skills, herdr, ...) are
  # not part of the users type, so the type's getSubOptions misses them; each
  # evaluated user (valueMeta) has the full set.
  homeOptions = lib.concatMap (
    machine:
    lib.optionals (machine.options ? home-manager) (
      map (user: user.configuration.options) (
        builtins.attrValues machine.options.home-manager.users.valueMeta.attrs
      )
    )
  ) machines;
in
{
  # phalanx's package set: nixpkgs plus our overlays.
  nixpkgs = flake.nixosConfigurations.phalanx.pkgs;

  options = {
    nixos = relocate (merge (map (machine: machine.options) machines));
    home-manager = relocate (merge homeOptions);
    # Needs `debug = true` in flake.nix.
    flake-parts = relocate flake.debug.options;
  };
}
