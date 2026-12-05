{ self, ... }: {
  nixidy.envs.prod.apps.alloy =
    {
      config,
      charts,
      ...
    }:
    let
      namespace = "alloy";
      domain = config.noosphere.domain;
    in
    {
      applications.alloy = {
        inherit namespace;
        createNamespace = true;
        helm.releases.alloy = {
          chart = charts.grafana.alloy-operator;
          includeCRDs = true;

          values = {
            # Leader-elected operator: extra replicas only shorten failover,
            # and all three ran on luna. HA decision 2026-12-01.
            replicaCount = 1;
          };
        };

        yamls = [
          ''
            apiVersion: cert-manager.io/v1
            kind: Certificate
            metadata:
              name: alloy-tls
              namespace: observability
            spec:
              secretName: alloy-tls
              issuerRef:
                kind: ClusterIssuer
                name: letsencrypt-cloudflare
              dnsNames:
                - alloy.${domain}
          ''
        ];

        ingresses.alloy-ip-root = {
          namespace = "observability";
          host = "alloy.${domain}";
          service = "default-alloy";
          port = 12345;
          tlsSecret = "alloy-tls";
          issuer = false;
          # The Alloy UI has no login of its own.
          sso.groups = [ "admin" ];
        };

        resources.alloys.default = {
          metadata = {
            namespace = "observability";
          };

          spec = {
            configMap = {
              content = ''
                discovery.kubernetes "operator_pods" {
                  role = "pod"

                  namespaces {
                    names = ["operator"]
                  }

                  selectors {
                    role  = "pod"
                    label = "app.kubernetes.io/name=alloy-operator"
                  }
                }

                prometheus.exporter.self "default" {}

                prometheus.scrape "default" {
                  targets    = prometheus.exporter.self.default.targets
                  forward_to = [prometheus.remote_write.local_prom.receiver]
                }

                 prometheus.remote_write "local_prom" {
                   endpoint {
                     url = "http://prometheus-prometheus.observability.svc:9090/api/v1/write"
                   }
                 }
              '';
            };

            # alloy = {
            #   clustering = {
            #     enabled = true;
            #     name = "omnissiah";
            #   };
            # };
            # controller = {
            #   replicas = 3;
            #   type = "daemonset";
            #   # enableStatefulSetAutoDeletePVC = true;
            #   # volumeClaimTemplates = {
            #   #   metadata = ["alloy-wal"];
            #   # };
            # };

            # ingress = {
            #   enabled = true;
            #   ingressClassName = "traefik";
            #   hosts = ["alloy.${domain}"];
            #   tls = ["alloy-tls"];
            # };
          };
        };
      };
    };

  perSystem = { system, ... }: {
    nixidy.crds.definitions.alloy-operator.chart =
      self.inputs.nixhelm.chartsDerivations.${system}.grafana.alloy-operator;
  };
}
