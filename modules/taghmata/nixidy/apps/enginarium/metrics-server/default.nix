{ ... }: {
  nixidy.envs.prod.apps.metrics-server = { charts, ... }: {
    applications.metrics-server = {
      namespace = "metrics-server";
      createNamespace = true;
      helm.releases.metrics-server = {
        chart = charts.kubernetes-sigs.metrics-server;
        values.resources.requests = {
          cpu = "25m";
          memory = "128Mi";
        };
      };
    };
  };
}
