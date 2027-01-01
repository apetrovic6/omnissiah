{ self, ... }: {
  nixidy.envs.prod.apps.sops-secrets-operator = { charts, ... }: {
    applications.sops-secrets = {
      output.path = "./sops-secrets-operator";
      namespace = "sops";
      createNamespace = true;

      # HOM-77. The chart has no value for it. Every app's secrets come from here.
      resources.deployments.sops-secrets-operator.spec.template.spec.priorityClassName =
        "platform-critical";

      helm.releases.sops-secrets-operator = {
        chart = charts.isindir.sops-secrets-operator;
        extraOpts = [
          "--kube-version"
          "1.35.0"
        ];
        values = {
          # BestEffort before HOM-52. 7 days of VictoriaMetrics ending
          # 2026-12-10: CPU p95 1.0m / max 1.1m, working set p95 62Mi /
          # max 63Mi -> 10m / 96Mi (p95 rounded up; 64Mi would sit on the
          # peak). No limits: it materialises every SopsSecret on the
          # cluster, and an OOM kill stalls secret rotation everywhere.
          resources.requests = {
            cpu = "10m";
            memory = "96Mi";
          };

          secretsAsFiles = [
            {
              mountPath = "/etc/sops-age-key-file";
              name = "sops-age-key-file";
              secretName = "sops-age-key-file";
            }
          ];

          extraEnv = [
            {
              name = "SOPS_AGE_KEY_FILE";
              value = "/etc/sops-age-key-file/key";
            }
          ];
        };
      };
    };
  };

  perSystem = { system, ... }: {
    nixidy.crds.definitions.sops-secrets-operator.chart =
      self.inputs.nixhelm.chartsDerivations.${system}.isindir.sops-secrets-operator;
  };
}
