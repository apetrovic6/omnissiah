# The VictoriaLogs datasource plugin image (HOM-71), shared by default.nix (the
# init container that copies it into Grafana's plugin dir) and victorialogs.nix
# (the datasource and dashboard, which need the plugin).
#
# Built by `nix build .#grafana-victorialogs-plugin-image` (plugin 0.36.1,
# services/grafana-victorialogs-plugin) and pushed to Zot by the owner
# (docs/manual.md "VictoriaLogs"). `digest` is the registry manifest digest;
# while it is null none of the three is rendered.
{
  repository = "homelab/grafana-victorialogs-plugin";
  digest = null;
}
