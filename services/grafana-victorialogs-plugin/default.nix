# The VictoriaLogs datasource plugin for Grafana (HOM-71), pinned by hash and
# shipped as a Zot image, so Grafana never downloads plugins at start.
#
#   nix build .#grafana-victorialogs-plugin        # the plugin directory
#   nix build .#grafana-victorialogs-plugin-image  # image tarball for skopeo
#
# Deployed by modules/taghmata/nixidy/apps/augur/grafana/victorialogs.nix; push
# recipe in docs/manual.md "VictoriaLogs".
{
  pkgs,
  lib ? pkgs.lib,
}:
let
  grafana-victorialogs-plugin = pkgs.callPackage ./package.nix { };
in
{
  package = grafana-victorialogs-plugin;
  image = pkgs.callPackage ./image.nix { inherit grafana-victorialogs-plugin; };
}
