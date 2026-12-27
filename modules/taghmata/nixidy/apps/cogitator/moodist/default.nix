# Moodist (HOM-156): ambient sounds for focus, a static PWA. Internal only:
# LAN and the Pangolin VPN, no Pocket ID. docs/manual.md "Moodist (HOM-156)".
{ ... }:
{
  nixidy.envs.prod.apps.moodist =
    { config, ... }:
    let
      namespace = "moodist";
      domain = config.noosphere.domain;
      labels = {
        app = "moodist";
      };
      pve2Pool = import ../../_pve2-pool.nix;
      # nobody; the image has no user of its own.
      uid = 65534;
    in
    {
      applications.moodist = {
        inherit namespace;
        createNamespace = true;

        resources.deployments.moodist = {
          metadata = {
            name = "moodist";
            labels = labels;
          };

          spec = {
            replicas = 1;
            selector.matchLabels = labels;

            template = {
              metadata.labels = labels;

              spec = {
                inherit (pve2Pool) tolerations affinity;
                priorityClassName = "best-effort-apps";
                automountServiceAccountToken = false;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = uid;
                  runAsGroup = uid;
                  seccompProfile.type = "RuntimeDefault";
                };
                # Caddy writes its autosave config and storage here
                # (XDG_CONFIG_HOME, XDG_DATA_HOME); nothing worth keeping.
                volumes = [
                  {
                    name = "config";
                    emptyDir = { };
                  }
                  {
                    name = "data";
                    emptyDir = { };
                  }
                ];
                containers = [
                  {
                    name = "moodist";
                    # Upstream's image: the Astro build served by Caddy on 8080.
                    image = "ghcr.io/remvze/moodist:v3.1.1@sha256:44367c9ca0f1ec93a28dd3715ad39fa8e69e25cb64931ab655f86954c2ee4b93";

                    ports = [
                      {
                        name = "http";
                        containerPort = 8080;
                        protocol = "TCP";
                      }
                    ];

                    securityContext = {
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      # The Caddy binary carries the file capability
                      # cap_net_bind_service: with it outside the bounding set,
                      # exec fails with "Operation not permitted". Port 8080
                      # does not need it.
                      capabilities = {
                        drop = [ "ALL" ];
                        add = [ "NET_BIND_SERVICE" ];
                      };
                    };

                    volumeMounts = [
                      {
                        name = "config";
                        mountPath = "/config";
                      }
                      {
                        name = "data";
                        mountPath = "/data";
                      }
                    ];

                    readinessProbe.httpGet = {
                      path = "/";
                      port = "http";
                    };
                    livenessProbe = {
                      httpGet = {
                        path = "/";
                        port = "http";
                      };
                      periodSeconds = 30;
                    };

                    # Caddy serving static files: about 14 MiB RSS under
                    # podman. Request keeps it out of BestEffort.
                    resources.requests = {
                      cpu = "5m";
                      memory = "32Mi";
                    };
                  }
                ];
              };
            };
          };
        };

        resources.services.moodist = {
          metadata = {
            name = "moodist";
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

        ingresses.moodist-ip-root = {
          inherit namespace;
          host = "moodist.${domain}";
          service = "moodist";
          port = 80;
          tlsSecret = "moodist-tls";
          auth.public = "a static PWA with no accounts or data; LAN and VPN only by design (HOM-156)";
          glance = {
            name = "Moodist";
            icon = "https://cdn.jsdelivr.net/gh/selfhst/icons@main/svg/moodist.svg";
            description = "Ambient sounds for focus";
            id = "moodist";
            parent = "moodist";
            category = "productivity";
          };
        };
      };
    };
}
