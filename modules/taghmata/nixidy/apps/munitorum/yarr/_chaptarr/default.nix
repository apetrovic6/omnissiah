# Chaptarr: ebooks and audiobooks, a fork of Readarr. docs/manual.md "Chaptarr".
#
# Beta software that has deleted people's books, so the library from before it,
# /data/media/books, is mounted read-only over the share. Chaptarr keeps its own
# under /data/media/chaptarr, on the same mount as the downloads, so imports are
# hardlinks.
#
# Not built with ../_arr.nix: it has its own key Secret, a third database, no
# login of its own, and a job that connects it to SABnzbd and Prowlarr.
{
  yarr,
  config,
  cartographa,
  lib,
  ...
}:
let
  inherit (yarr) namespace;
  name = "chaptarr";
  host = "${name}.${config.noosphere.domain}";
  port = 8789;
  service = app: "${app}.${namespace}.svc.cluster.local";
  image = "chaptarr/chaptarr:0.9.1000@sha256:bacb27cc04abe1900412df45ad5ad4e392368fe3e783012824b2ad768c72daa1";
  library = "/data/media/chaptarr";
  reloaderHelpers = import ../../../../_modules/reloader.nix { inherit lib; };
  setupScript = builtins.readFile ./setup.py;

  env = name: value: { inherit name value; };
  fromSecret = name: secret: key: {
    inherit name;
    valueFrom.secretKeyRef = {
      name = secret;
      inherit key;
    };
  };

  # The app answers only to the names in AllowedHosts, so not to the pod's IP.
  ping = {
    httpGet = {
      path = "/ping";
      inherit port;
      httpHeaders = [ (env "Host" host) ];
    };
    timeoutSeconds = 5;
  };
in
{
  applications.${name} = {
    inherit (reloaderHelpers) ignoreDifferences;

    sopsSecrets = [
      "pg-chaptarr-sopssecret"
      "chaptarr-api-key"
    ];

    # Settings and covers; the rest is in Postgres.
    resources.persistentVolumeClaims.chaptarr-pvc = {
      metadata = {
        inherit namespace;
        annotations."argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
      };
      spec = {
        accessModes = [ "ReadWriteOnce" ];
        storageClassName = "longhorn";
        resources.requests.storage = "5Gi";
      };
    };

    resources.deployments.${name} = {
      metadata = {
        inherit namespace;
        labels.app = name;
        annotations = reloaderHelpers.autoAnnotation;
      };
      spec = {
        # The config volume is ReadWriteOnce, and only one pod may migrate.
        strategy.type = "Recreate";
        selector.matchLabels.app = name;
        template = {
          metadata.labels.app = name;
          spec = {
            priorityClassName = "best-effort-apps";
            automountServiceAccountToken = false;
            initContainers = [
              {
                name = "library-folders";
                inherit image;
                command = [
                  "mkdir"
                  "-p"
                  "${library}/audiobooks"
                  "${library}/ebooks"
                  "${library}/recycle"
                ];
                securityContext = {
                  runAsUser = 1031;
                  runAsGroup = 65537;
                  runAsNonRoot = true;
                  allowPrivilegeEscalation = false;
                  readOnlyRootFilesystem = true;
                  capabilities.drop = [ "ALL" ];
                };
                volumeMounts = [
                  {
                    name = "data";
                    mountPath = "/data";
                  }
                ];
              }
            ];
            containers = [
              {
                inherit name image;
                # Starts as root and drops to PUID itself.
                securityContext.allowPrivilegeEscalation = false;
                env = [
                  (env "PUID" "1031")
                  (env "PGID" "65537")
                  (env "Chaptarr__Postgres__Host" "${yarr.dbClusterName}-rw")
                  (env "Chaptarr__Postgres__Port" "5432")
                  (fromSecret "Chaptarr__Postgres__User" "pg-chaptarr-password" "username")
                  (fromSecret "Chaptarr__Postgres__Password" "pg-chaptarr-password" "password")
                  (env "Chaptarr__Postgres__MainDb" "chaptarr")
                  (env "Chaptarr__Postgres__LogDb" "chaptarr-logs")
                  (env "Chaptarr__Postgres__CacheDb" "chaptarr-cache")
                  (env "Chaptarr__Server__Port" (toString port))
                  (env "Chaptarr__Server__AllowedHosts" "${host},${service name}")
                  # Pocket ID is in front (the Ingress below). The API still
                  # needs the key.
                  (env "Chaptarr__Auth__Method" "External")
                  (env "Chaptarr__Auth__Required" "Enabled")
                  (fromSecret "Chaptarr__Auth__ApiKey" "chaptarr-api-key" "CHAPTARR_API_KEY")
                  # As in ../_arr.nix (HOM-139).
                  (env "DOTNET_GCConserveMemory" "5")
                ];
                ports = [ { containerPort = port; } ];
                volumeMounts = [
                  {
                    name = "config";
                    mountPath = "/config";
                  }
                  {
                    name = "data";
                    mountPath = "/data";
                  }
                  {
                    name = "old-books";
                    mountPath = "/data/media/books";
                    readOnly = true;
                  }
                ];
                # Migrations run before it listens. Up to 5 minutes.
                startupProbe = ping // {
                  periodSeconds = 5;
                  failureThreshold = 60;
                };
                readinessProbe = ping // {
                  periodSeconds = 15;
                };
                # Empty, under podman: 145 MiB at most. The request is what
                # Lidarr needs with a library.
                resources = {
                  requests = {
                    cpu = "60m";
                    memory = "304Mi";
                  };
                  limits.memory = "1Gi";
                };
              }
            ];
            volumes = [
              {
                name = "config";
                persistentVolumeClaim.claimName = "chaptarr-pvc";
              }
              {
                name = "data";
                nfs = {
                  server = cartographa.hosts.manjaca.ip;
                  path = "/volume1/data/";
                };
              }
              {
                name = "old-books";
                nfs = {
                  server = cartographa.hosts.manjaca.ip;
                  path = "/volume1/data/media/books";
                  readOnly = true;
                };
              }
            ];
          };
        };
      };
    };

    resources.configMaps.chaptarr-setup = {
      metadata = { inherit namespace; };
      data."setup.py" = setupScript;
    };

    # After every sync, so a new key or a changed script is applied by itself.
    resources.jobs.chaptarr-setup = {
      metadata = {
        inherit namespace;
        annotations = {
          "argocd.argoproj.io/hook" = "PostSync";
          "argocd.argoproj.io/hook-delete-policy" = "BeforeHookCreation";
        };
      };
      spec = {
        backoffLimit = 4;
        template.spec = {
          restartPolicy = "Never";
          automountServiceAccountToken = false;
          securityContext = {
            runAsNonRoot = true;
            runAsUser = 65534;
            runAsGroup = 65534;
            seccompProfile.type = "RuntimeDefault";
          };
          containers = [
            {
              name = "setup";
              image = "python:3.14-alpine@sha256:9585527f17c3a40b81ccc6ddaedf7c50752e761dab54968009f7a4b634d4cc67";
              command = [
                "python3"
                "/scripts/setup.py"
              ];
              env = [
                (env "CHAPTARR_URL" "http://${service name}")
                (env "PROWLARR_URL" "http://${service "prowlarr"}")
                (env "SABNZBD_URL" "http://${service "sabnzbd"}")
                (env "LIBRARY" library)
                (fromSecret "CHAPTARR_API_KEY" "chaptarr-api-key" "CHAPTARR_API_KEY")
                (fromSecret "PROWLARR_API_KEY" "arr-api-keys" "PROWLARR_API_KEY")
                (fromSecret "SABNZBD_API_KEY" "arr-api-keys" "SABNZBD_API_KEY")
              ];
              securityContext = {
                allowPrivilegeEscalation = false;
                readOnlyRootFilesystem = true;
                capabilities.drop = [ "ALL" ];
              };
              resources = {
                requests = {
                  cpu = "10m";
                  memory = "32Mi";
                };
                limits.memory = "128Mi";
              };
              volumeMounts = [
                {
                  name = "scripts";
                  mountPath = "/scripts";
                  readOnly = true;
                }
              ];
            }
          ];
          volumes = [
            {
              name = "scripts";
              configMap.name = "chaptarr-setup";
            }
          ];
        };
      };
    };

    resources.services.${name} = {
      metadata = { inherit namespace; };
      spec = {
        type = "ClusterIP";
        selector.app = name;
        ports = [
          {
            protocol = "TCP";
            port = 80;
            targetPort = port;
          }
        ];
      };
    };

    ingresses.chaptarr-ip-root = {
      inherit namespace host;
      service = name;
      port = 80;
      tlsSecret = "chaptarr-tls";
      protect = true;
      # The app has no roles: everybody who gets in can change its settings.
      sso.groups = [
        "admin"
        "users"
      ];
      glance = {
        name = "Chaptarr";
        icon = "di:chaptarr";
        description = "Ebooks and audiobooks";
        family = "Find ebooks and audiobooks";
        id = name;
        parent = name;
        category = "yarr";
      };
    };
  };
}
