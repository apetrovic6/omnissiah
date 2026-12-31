# The VictoriaLogs datasource plugin for Grafana (HOM-71), pinned by hash and
# run from the Nix store by Grafana's init container, so Grafana never downloads
# plugins at start.
#
#   nix build .#grafana-victorialogs-plugin            # the plugin directory
#   nix build .#grafana-victorialogs-plugin-installer  # what the init container runs
#
# Deployed by modules/taghmata/nixidy/apps/augur/grafana; docs/manual.md "VictoriaLogs".
{
  pkgs,
  lib ? pkgs.lib,
}:
let
  grafana-victorialogs-plugin = pkgs.callPackage ./package.nix { };
in
{
  package = grafana-victorialogs-plugin;
  installer = pkgs.callPackage ./installer.nix { inherit grafana-victorialogs-plugin; };
}
