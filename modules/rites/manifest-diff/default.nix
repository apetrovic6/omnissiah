# manifest-diff: the pull request comment that sums up how the rendered
# cluster manifests change, per app (.forgejo/workflows/secret-scan.yml).
# docs/manual.md "Manifest diff comment (HOM-81)".
{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    let
      manifest-diff = pkgs.callPackage ./_package.nix { };
    in
    {
      packages.manifest-diff = manifest-diff;

      apps.manifest-diff = {
        type = "app";
        meta.description = "Summarise how the rendered cluster manifests change between two commits";
        program = lib.getExe manifest-diff;
      };
    };
}
