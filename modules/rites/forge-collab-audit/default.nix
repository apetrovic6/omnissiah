# Forge write-access audit (docs/manual.md "Forge write-access audit").
{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        forge-collab-audit = pkgs.callPackage ./_package.nix { };
      };
    };
}
