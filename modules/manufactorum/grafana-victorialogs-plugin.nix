# The Grafana VictoriaLogs datasource plugin (HOM-71) and the init-container
# image that installs it. The image goes to Zot (homelab/grafana-victorialogs-plugin).
{ ... }: {
  perSystem =
    { pkgs, lib, ... }:
    let
      plugin = import ../../services/grafana-victorialogs-plugin { inherit pkgs lib; };
    in
    {
      packages.grafana-victorialogs-plugin = plugin.package;
      packages.grafana-victorialogs-plugin-image = plugin.image;
    };
}
