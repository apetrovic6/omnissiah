# Renovate's fork-to-upstream pull request mirror (README "Renovate").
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
