{ ... }: {
  nixidy.envs.prod.apps.tautulli =
    {
      cartographa,
      config,
      lib,
      ...
    }:
    let
      # With the other media apps. The seerr app ships the Namespace.
      namespace = "yarr";
      host = "tautulli.${config.noosphere.domain}";
      port = 8181;
      plexHost = cartographa.hosts.cerberus.ip;
      plexPort = "32400";
      labels = {
        app = "tautulli";
      };
    in
    {
      applications.tautulli = {
        inherit namespace;
        syncPolicy.syncOptions.serverSideApply = true;

        resources.persistentVolumeClaims.tautulli-config = {
          metadata.annotations."argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            storageClassName = "longhorn";
            # The volume from the old tautulli namespace. Named, so that a claim
            # that can't have it stays Pending instead of getting an empty one.
            volumeName = "pvc-e955f465-f94e-4ee9-a56b-6f93e7780ed5";
            resources.requests.storage = "5Gi";
          };
        };

        resources.deployments.tautulli = {
          metadata = { inherit labels; };
          spec = {
            # Live since 2026-12-08 (fresh install, no Cerberus history); 0 fences the writer.
            replicas = 1;
            # SQLite must have only one writer, even during upgrades.
            strategy.type = "Recreate";
            selector.matchLabels = labels;
            template = {
              metadata = { inherit labels; };
              spec = {
                priorityClassName = "best-effort-apps";
                automountServiceAccountToken = false;
                volumes = [
                  {
                    name = "config";
                    persistentVolumeClaim.claimName = "tautulli-config";
                  }
                ];
                containers = [
                  {
                    name = "tautulli";
                    # Match the Tautulli source tag in the locked nixpkgs package.
                    image = "docker.io/tautulli/tautulli:v2.19.1@sha256:239cd6dbc429a0eb441bdf88a7a015871e2d4d6e02b6e6039af30c0487528a8e";
                    # The image's entrypoint uses /config for both config.ini and SQLite.
                    volumeMounts = [
                      {
                        name = "config";
                        mountPath = "/config";
                      }
                    ];
                    ports = [
                      {
                        name = "http";
                        containerPort = port;
                        protocol = "TCP";
                      }
                    ];
                    env = lib.mapAttrsToList (name: value: { inherit name value; }) {
                      TAUTULLI_HTTP_HOST = "0.0.0.0";
                      TAUTULLI_HTTP_PORT = toString port;
                      TAUTULLI_HTTP_ROOT = "/";
                      TAUTULLI_HTTP_PROXY = "1";
                      TAUTULLI_ENABLE_HTTPS = "0"; # Traefik terminates TLS.

                      # Use the restored tree without rewriting host paths in config.ini.
                      TAUTULLI_LOG_DIR = "/config/logs";
                      TAUTULLI_BACKUP_DIR = "/config/backups";
                      TAUTULLI_CACHE_DIR = "/config/cache";
                      TAUTULLI_EXPORT_DIR = "/config/exports";
                      TAUTULLI_NEWSLETTER_DIR = "/config/newsletters";

                      # The restored config still provides Plex auth and server identity.
                      TAUTULLI_PMS_IP = plexHost;
                      TAUTULLI_PMS_PORT = plexPort;
                      TAUTULLI_PMS_SSL = "0";
                      # Override a cached PMS URL from the old host as well.
                      TAUTULLI_PMS_URL = "http://${plexHost}:${plexPort}";
                    };
                    resources = {
                      requests = {
                        cpu = "50m";
                        memory = "128Mi";
                      };
                      limits = {
                        cpu = "500m";
                        memory = "512Mi";
                      };
                    };
                    # The bare status endpoint needs neither credentials nor a Plex connection.
                    readinessProbe = {
                      httpGet = {
                        path = "/status";
                        port = "http";
                      };
                      periodSeconds = 10;
                      timeoutSeconds = 2;
                    };
                  }
                ];
              };
            };
          };
        };

        resources.services.tautulli = {
          metadata = { inherit labels; };
          spec = {
            type = "ClusterIP";
            selector = labels;
            ports = [
              {
                name = "http";
                # 80 like the other yarr apps; the pod listens on 8181.
                port = 80;
                protocol = "TCP";
                targetPort = "http";
              }
            ];
          };
        };

        ingresses.tautulli-ip-root = {
          inherit namespace host;
          port = 80;
          service = "tautulli";
          tlsSecret = "tautulli-tls";
          auth.native = "Tautulli's own login, set in its restored config";
          glance = {
            name = "Tautulli";
            icon = "https://cdn.jsdelivr.net/gh/selfhst/icons@main/svg/tautulli.svg";
            description = "Plex statistics";
            id = "tautulli";
            parent = "tautulli";
            category = "media";
          };
        };
      };
    };
}
