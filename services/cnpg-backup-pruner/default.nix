{
  pkgs,
  lib ? pkgs.lib,
}:
let
  cnpg-backup-pruner = pkgs.callPackage ./package.nix { };
in
{
  package = cnpg-backup-pruner;
  # Push to Zot with skopeo; the recipe is in docs/manual.md "Upgrading davical-go".
  image = pkgs.callPackage ./image.nix { inherit cnpg-backup-pruner; };
}
