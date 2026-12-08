{ ... }: {
  nixidy.envs.prod.apps.excalidraw =
    { config, ... }:
    let
      namespace = "excalidraw";
      domain = config.noosphere.domain;
      labels = {
        app = "excalidraw";
      };
      pve2Pool = import ../../_pve2-pool.nix;
    in
    {
      applications.excalidraw = {
        inherit namespace;
        createNamespace = true;

        resources.deployments.excalidraw = {
          metadata = {
            name = "excalidraw";
            labels = labels;
          };

          spec = {
            replicas = 1;
            selector.matchLabels = labels;

            template = {
              metadata.labels = labels;

              spec = {
                inherit (pve2Pool) tolerations affinity;
                containers = [
                  {
                    name = "excalidraw";
                    # `latest` as of 2026-12-08, pinned to the digest that was running.
                    image = "docker.io/excalidraw/excalidraw@sha256:f7ee194addd607bf831d2af0f0a34463dd4225e426cf35199ef0b12a803398e9";

                    ports = [
                      {
                        name = "http";
                        containerPort = 80;
                        protocol = "TCP";
                      }
                    ];
                  }
                ];
              };
            };
          };
        };

        ingresses.excalidraw-ip-root = {
          inherit namespace;
          host = "excalidraw.${domain}";
          service = "excalidraw";
          port = 80;
          tlsSecret = "excalidraw-tls";
          glance = {
            name = "Excalidraw";
            icon = "https://cdn.jsdelivr.net/gh/selfhst/icons@main/svg/excalidraw.svg";
            description = "Draw diagrams";
            id = "excalidraw";
            parent = "excalidraw";
            category = "utils";
          };
        };

        resources.services.excalidraw = {
          metadata = {
            name = "excalidraw";
            labels = labels;
          };

          spec = {
            type = "ClusterIP";
            selector = labels;

            ports = [
              {
                name = "http";
                protocol = "TCP";
                port = 80;
                targetPort = "http";
              }
            ];
          };
        };
      };
    };
}
