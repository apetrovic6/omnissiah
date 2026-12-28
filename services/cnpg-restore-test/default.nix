{
  pkgs,
  lib ? pkgs.lib,
}:
let
  cnpg-restore-test = pkgs.callPackage ./package.nix { };
in
{
  package = cnpg-restore-test;
  # An OCI layout. Push it as in docs/manual.md "CNPG restore tests (HOM-174)".
  image = pkgs.callPackage ./image.nix { inherit cnpg-restore-test; };
}
