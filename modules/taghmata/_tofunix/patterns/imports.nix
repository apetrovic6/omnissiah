# OpenTofu `import` blocks, collected from every module.
#
# The pinned tofunix module has no import option, and its `final` is
# `types.attrs`, which merges definitions shallowly: when two modules each
# set `final.import`, one list silently replaces the other (yarr's seven
# imports vanished behind nas.nix's, 2026-12-16). Modules add to `importBlocks`
# instead; this is the only place that writes `final.import`.
{ config, lib, ... }:
{
  options.importBlocks = lib.mkOption {
    type = lib.types.listOf (lib.types.attrsOf lib.types.str);
    default = [ ];
    description = "OpenTofu import blocks (`{ to = \"<type>.<name>\"; id = \"...\"; }`).";
  };

  config.final = lib.mkIf (config.importBlocks != [ ]) { import = config.importBlocks; };
}
