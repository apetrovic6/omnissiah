# `flake.homeModules.<name>`: Home Manager modules by feature name, for the
# users under this directory (./apetrovic) and anyone else who imports them.
#
# The values are imported as they are, usually paths. flake-parts'
# `flake.modules.homeManager` would do the same job, but it wraps every module
# in one more `{ _class; _file; imports = [ m ]; }`. The module system
# collects imports breadth-first (genericClosure), so the extra level moves a
# feature in the merge order: home.packages came out reordered and every
# workstation's toplevel changed (HOM-243).
{ lib, flake-parts-lib, ... }:
{
  options.flake = flake-parts-lib.mkSubmoduleOptions {
    homeModules = lib.mkOption {
      type = lib.types.lazyAttrsOf lib.types.raw;
      default = { };
      description = "Home Manager modules by feature name, imported unwrapped.";
    };
  };
}
