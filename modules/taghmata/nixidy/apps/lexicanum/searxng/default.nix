{ ... }: {
  nixidy.envs.prod.apps.searxng =
    { config, ... }:
    let
      namespace = "searxng";
      domain = config.noosphere.domain;
      labels = {
        app = "searxng";
      };
    in
    {
      applications.searxng = {
        inherit namespace;
        createNamespace = true;

        resources.persistentVolumeClaims.searxng-pvc = {
          metadata = {
            inherit namespace;
            annotations = {
              "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
              "argocd.argoproj.io/sync-wave" = "0";
            };
          };
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            storageClassName = "longhorn-rec-1";
            resources.requests.storage = "1Gi";
          };
        };

        resources.deployments.searxng = {
          metadata = {
            inherit namespace labels;
          };

          spec = {
            replicas = 1;

            # The PVC is ReadWriteOnce: a rolling update deadlocks (the new pod waits for the volume

            # the old pod holds, the old pod waits for the new one to be Ready).

            strategy.type = "Recreate";
            selector.matchLabels = labels;

            template = {
              metadata = { inherit labels; };
              spec = {
                priorityClassName = "best-effort-apps";
                # The app never talks to the Kubernetes API (HOM-348).
                automountServiceAccountToken = false;
                volumes = [
                  {
                    name = "searxng";
                    persistentVolumeClaim.claimName = "searxng-pvc";
                  }
                ];

                containers = [
                  {
                    name = "searxng";
                    image = "docker.io/searxng/searxng:2026.12.20-a2522c85b@sha256:28f72cb4c9b3c6d3e9cf597c76ffb73dbb29d17af5bf666a99d8dae41fe06774";
                    ports = [ { containerPort = 8080; } ];
                    readinessProbe.httpGet = {
                      path = "/healthz";
                      port = 8080;
                    };
                    volumeMounts = [
                      {
                        name = "searxng";
                        mountPath = "/etc/searxng";
                      }

                      {
                        name = "searxng";
                        mountPath = "/var/cache/searxng";
                      }
                    ];

                    env = [
                      {
                        name = "SEARXNG_BASE_URL";
                        value = "https://searx.${domain}";
                      }
                    ];

                    resources.requests = {
                      cpu = "40m";
                      memory = "144Mi";
                    };
                  }
                ];
              };
            };
          };
        };

        resources.services.searxng = {
          metadata = {
            inherit namespace;
          };
          spec = {
            type = "ClusterIP";
            selector = labels;
            ports = [
              {
                protocol = "TCP";
                port = 80;
                targetPort = 8080;
              }
            ];
          };
        };

        ingresses.searxng-ip-root = {
          inherit namespace;
          host = "searx.${domain}";
          service = "searxng";
          port = 80;
          tlsSecret = "searxng-tls";
          auth.public = "no login yet; HOM-76 decides whether it stays open on the LAN";
          protect = true;
          glance = {
            name = "SearXNG";
            icon = "di:searxng";
            description = "Private Meta Search Engine";
            family = "Search the web privately";
            id = "searxng";
            parent = "searxng";
            category = "utils";
          };
        };
      };
    };
}
