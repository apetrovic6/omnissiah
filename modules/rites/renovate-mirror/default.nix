# Renovate's fork-to-upstream pull request mirror (docs/manual.md "Renovate").
{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        renovate-mirror = pkgs.callPackage ./_package.nix { };
      };
    };
}
