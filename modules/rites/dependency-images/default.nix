# PR dependency image check (`dependency-images`, stdlib-only Go).
{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        dependency-images = pkgs.callPackage ./_package.nix { };
      };
    };
}
