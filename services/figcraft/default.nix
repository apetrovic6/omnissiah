# figcraft-server — team file store and live-collaboration server for FigCraft
# (HOM-219). Packaged from upstream's release binary, not from source, because
# the server is a Rust workspace member that pulls the whole engine/codec stack
# in through collab-net and upstream ships no server image.
#
#   nix build .#figcraft-server        # the patched binary
#   nix build .#figcraft-server-image  # docker/podman image tarball
#
# The image is deployed to the taghmata cluster through Zot (not Harbor):
# modules/taghmata/nixidy/apps/cogitator/figcraft and docs/manual.md "FigCraft".
{
  pkgs,
  lib ? pkgs.lib,
}:
let
  figcraft-server = pkgs.callPackage ./package.nix { };
in
{
  inherit figcraft-server;

  # The package itself (the patched `figcraft-server` binary + its docs).
  package = figcraft-server;

  # `docker load < $(nix build .#figcraft-server-image)` — or copy it straight
  # to Zot with skopeo (docs/manual.md "FigCraft").
  image = pkgs.callPackage ./image.nix { inherit figcraft-server; };
}
