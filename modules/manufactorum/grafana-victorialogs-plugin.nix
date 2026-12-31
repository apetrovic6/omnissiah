# The Grafana VictoriaLogs datasource plugin (HOM-71) and the program that
# installs it, which Grafana's init container runs through nixkube.
{ ... }: {
  perSystem =
    { pkgs, lib, ... }:
    let
      plugin = import ../../services/grafana-victorialogs-plugin { inherit pkgs lib; };
    in
    {
      packages.grafana-victorialogs-plugin = plugin.package;
      packages.grafana-victorialogs-plugin-installer = plugin.installer;
    };
}
