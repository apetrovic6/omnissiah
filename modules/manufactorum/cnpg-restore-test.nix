# cnpg-restore-test (HOM-174): the flake packages for the Go binary and its
# image. The image goes to Zot (homelab/cnpg-restore-test).
{ ... }: {
  perSystem =
    { pkgs, lib, ... }:
    let
      restoreTest = import ../../services/cnpg-restore-test { inherit pkgs lib; };
    in
    {
      packages.cnpg-restore-test = restoreTest.package;
      packages.cnpg-restore-test-image = restoreTest.image;
    };
}
