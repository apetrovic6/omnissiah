# cnpg-backup-pruner (HOM-136): the flake packages for the Go binary and its
# image. The image goes to Zot (homelab/cnpg-backup-pruner).
{ ... }: {
  perSystem =
    { pkgs, lib, ... }:
    let
      pruner = import ../../services/cnpg-backup-pruner { inherit pkgs lib; };
    in
    {
      packages.cnpg-backup-pruner = pruner.package;
      packages.cnpg-backup-pruner-image = pruner.image;
    };
}
