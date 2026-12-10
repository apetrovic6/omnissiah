# Blocky metrics dashboard. VictoriaMetrics owns the scrapes and alerts.
{ ... }: {
  nixidy.envs.prod.apps.grafana-blocky = {
    # Blocky's own dashboard (docs/blocky-grafana.json of the pinned source),
    # picked up by the Grafana dashboard sidecar (label grafana_dashboard, as
    # the garage-operator and cloudnative-pg apps do). Changes against upstream,
    # made with jq: the `__inputs`/`__requires` import placeholders removed (the
    # `DS_PROMETHEUS` datasource template variable stays and resolves to the
    # default Prometheus datasource); the "Blocking control" canvas panel
    # removed, together with its `blocky_url` variable, since its buttons call
    # Blocky's API, which is deliberately not reachable from Grafana; the
    # neighbouring "Failed list downloads" stat widened into the gap.
    applications.prometheus-grafana.resources.configMaps.blocky-grafana-dashboard = {
      metadata = {
        namespace = "observability";
        labels.grafana_dashboard = "1";
      };
      data."blocky.json" = builtins.toJSON (
        builtins.fromJSON (builtins.readFile ./blocky-dashboard.json)
      );
    };
  };
}
