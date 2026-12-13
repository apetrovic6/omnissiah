# figcraft-server (HOM-219): the flake packages for the release binary and its
# container image. The image goes to Zot, not Harbor (Harbor is being retired).
{ ... }: {
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      figcraft = import ../../services/figcraft { inherit pkgs lib; };
    in
    {
      packages.figcraft-server = figcraft.package;
      packages.figcraft-server-image = figcraft.image;
    };
}
