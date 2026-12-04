# Automatic PR reviews with alibaba/open-code-review (plan:
# ~/.herdr/notes/open-code-review-plan.md). This file grows the NixOS module
# in the next commit; for now it only exposes the package.
{ ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      packages.open-code-review = pkgs.callPackage ./_ocr.nix { };
    };
}
