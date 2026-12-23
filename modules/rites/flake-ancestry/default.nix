{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    let
      flake-ancestry = pkgs.callPackage ./_package.nix { };
    in
    {
      packages.flake-ancestry = flake-ancestry;

      apps.flake-ancestry = {
        type = "app";
        meta.description = "Require forward Git ancestry for changed flake inputs";
        program = lib.getExe flake-ancestry;
      };
    };
}
