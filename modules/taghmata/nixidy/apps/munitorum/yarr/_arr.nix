# One of the *arr applications: a Deployment with its config on Longhorn, a
# Service and an Ingress, storing its data in the shared pg-yarr cluster
# (./default.nix declares the database and role).
#
#   (import ./_arr.nix { name = "radarr"; image = "..."; port = 7878; description = "Pvr"; auth.native = "..."; })
#   (import ./_arr.nix { name = "bazarr"; image = "..."; port = 6767; description = "..."; sso.groups = [ "admin" ]; })
{
  name,
  # The full image reference, version and digest. Each caller writes it out as a
  # plain string, because Renovate finds only those
  # (machines/ryza/_renovate-omnissiah-config.nix).
  image,
  # Port the application listens on.
  port,
  # Shown on the Glance dashboard.
  description,
  # The Ingress's auth mode (_modules/ingress.nix), exactly one of
  # `auth.native = "<why>"`, `auth.public = "<why>"` or `sso.groups = [ ... ]`.
  # Each app states its own: with none, the Ingress check fails the render.
  auth ? { },
  sso ? null,
  title ? lib.toSentenceCase name,
  # Prefix of the application's environment variables (<prefix>__POSTGRES__HOST).
  envPrefix ? lib.toUpper name,
  # Mounts the NAS media share and runs as its owner. Off for prowlarr, which
  # only manages indexers.
  mediaLibrary ? true,
  # How the database connection is passed. "servarr" is the *arr style
  # (<prefix>__POSTGRES__*, with a separate -logs database); "bazarr" is
  # Bazarr's POSTGRES_* variables and a single database.
  dbEnv ? "servarr",
  # .NET garbage collection tuning (HOM-139), off for bazarr, which is Python.
  dotnetGcTuning ? true,
  # Container resources (requests/limits), or null to leave them unset.
  resources ? null,
  # Opt in to Reloader (HOM-100): annotate the Deployment and ignore the reload
  # annotation for ArgoCD. Off by default; bazarr stays off.
  reloader ? false,
  lib,
}:
{
  yarr,
  config,
  cartographa,
  ...
}:
let
  domain = config.noosphere.domain;
  reloaderHelpers = import ../../../_modules/reloader.nix { inherit lib; };
  isBazarr = dbEnv == "bazarr";
  bazarrInitScript = builtins.readFile ./_patch-bazarr.py;

  secretEnv = envName: key: {
    name = envName;
    valueFrom.secretKeyRef = {
      name = "pg-${name}-password";
      inherit key;
    };
  };

  dbEnvs = {
    servarr = [
      {
        name = "${envPrefix}__POSTGRES__HOST";
        value = "${yarr.dbClusterName}-rw";
      }
      {
        name = "${envPrefix}__POSTGRES__PORT";
        value = "5432";
      }
      (secretEnv "${envPrefix}__POSTGRES__USER" "username")
      (secretEnv "${envPrefix}__POSTGRES__PASSWORD" "password")
      {
        name = "${envPrefix}__POSTGRES__MAINDB";
        value = "${name}";
      }
      {
        name = "${envPrefix}__POSTGRES__LOGDB";
        value = "${name}-logs";
      }
      {
        name = "${envPrefix}__SERVER__PORT";
        value = toString port;
      }
      {
        # Servarr config.xml environment override (wiki.servarr.com): the app's
        # effective API key is the generated one, whatever config.xml holds, so
        # rotation is `clan vars generate --regenerate --generator arr-api-keys`
        # + deploy. Radarr's prefix is deliberately lowercase (kept as
        # deployed); the .NET config binder is case-insensitive, and the Secret
        # key is always uppercase <APP>_API_KEY.
        name = "${envPrefix}__AUTH__APIKEY";
        valueFrom.secretKeyRef = {
          name = "arr-api-keys";
          key = "${lib.toUpper name}_API_KEY";
        };
      }
    ];

    bazarr = [
      {
        name = "POSTGRES_ENABLED";
        value = "true";
      }
      {
        name = "POSTGRES_HOST";
        value = "${yarr.dbClusterName}-rw";
      }
      {
        name = "POSTGRES_PORT";
        value = "5432";
      }
      {
        name = "POSTGRES_DATABASE";
        value = "${name}";
      }
      (secretEnv "POSTGRES_USERNAME" "username")
      (secretEnv "POSTGRES_PASSWORD" "password")
    ];
  };
in
{
  applications.${name} = {
    resources.persistentVolumeClaims."${name}-pvc" = {
      metadata = {
        inherit (yarr) namespace;

        annotations = {
          "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
          "argocd.argoproj.io/sync-wave" = "0";
        };
      };

      spec = {
        accessModes = [ "ReadWriteMany" ];
        storageClassName = "longhorn";
        resources.requests.storage = "2Gi";
      };
    };

    resources.configMaps.bazarr-init = lib.mkIf isBazarr {
      metadata = { inherit (yarr) namespace; };
      data."patch-api-keys.py" = bazarrInitScript;
    };

    resources.deployments.${name} = {
      metadata = {
        inherit (yarr) namespace;
        labels.app = "${name}";
      }
      // lib.optionalAttrs reloader {
        annotations = reloaderHelpers.autoAnnotation;
      };

      spec = {
        # The previous Bazarr must stop writing config before its replacement patches it.
        strategy.type = lib.mkIf isBazarr "Recreate";
        selector = {
          matchLabels = {
            app = "${name}";
          };
        };
      };

      spec.template = {
        metadata = {
          labels.app = "${name}";
          annotations = {
            "checksum/arr-api-keys" = yarr.apiKeysChecksum;
            "checksum/script" = lib.mkIf isBazarr (builtins.hashString "sha256" bazarrInitScript);
          };
        };
        spec.priorityClassName = "best-effort-apps";
        # The app never talks to the Kubernetes API (HOM-348).
        spec.automountServiceAccountToken = false;
        spec.initContainers = lib.mkIf isBazarr [
          {
            name = "patch-api-keys";
            inherit image;
            command = [
              "/lsiopy/bin/python3"
              "-B"
              "/scripts/patch-api-keys.py"
              "/config/config/config.yaml"
            ];
            env = yarr.sonarrRadarrKeyEnv ++ [
              {
                name = "PYTHONPATH";
                value = "/app/bazarr/bin/libs";
              }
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
                name = "config";
                mountPath = "/config";
              }
              {
                name = "init-scripts";
                mountPath = "/scripts";
                readOnly = true;
              }
            ];
          }
        ];
        spec.volumes = [
          {
            name = "config";
            persistentVolumeClaim.claimName = "${name}-pvc";
          }
        ]
        ++ lib.optionals mediaLibrary [
          {
            name = "data";
            nfs = {
              server = cartographa.hosts.manjaca.ip;
              path = "/volume1/data/";
            };
          }
        ]
        ++ lib.optionals isBazarr [
          {
            name = "init-scripts";
            configMap.name = "bazarr-init";
          }
        ];

        spec.containers = [
          (
            {
              name = "${name}";

              inherit image;
              volumeMounts = [
                {
                  name = "config";
                  mountPath = "/config";
                }
              ]
              ++ lib.optionals mediaLibrary [
                {
                  name = "data";
                  mountPath = "/data";
                }
              ];

              env =
                lib.optionals mediaLibrary [
                  {
                    name = "PUID";
                    value = "1031";
                  }
                  {
                    name = "PGID";
                    value = "65537";
                  }
                ]
                ++ dbEnvs.${dbEnv}
                # HOM-139: ask the .NET GC to compact harder and return memory.
                # The apps already run workstation GC (no System.GC.Server in
                # their runtimeconfig.json), so gcServer=0 would be a no-op.
                # 7-day working-set p95 before (VictoriaMetrics): radarr 378 Mi,
                # lidarr 253 Mi, sonarr 245 Mi, prowlarr 155 Mi, against
                # requests of 448/304/288/192 Mi; requests untouched (HOM-52).
                ++ lib.optionals dotnetGcTuning [
                  {
                    name = "DOTNET_GCConserveMemory";
                    value = "5";
                  }
                ];

              ports = [ { containerPort = port; } ];
            }
            # Bazarr only. The others roll over: with a readiness probe the old
            # pod would keep running while the new one migrates the shared
            # database. Give them `Recreate` first.
            // lib.optionalAttrs isBazarr {
              readinessProbe.httpGet = {
                path = "/api/system/ping";
                inherit port;
              };
            }
            // lib.optionalAttrs (resources != null) {
              inherit resources;
            }
          )
        ];
      };
    };

    resources.services.${name} = {
      metadata = {
        inherit (yarr) namespace;
      };

      spec = {
        type = "ClusterIP";
        selector = {
          app = "${name}";
        };

        ports = [
          {
            protocol = "TCP";
            port = 80;
            targetPort = port;
          }
        ];
      };
    };

    ingresses."${name}-ip-root" = {
      inherit (yarr) namespace;
      host = "${name}.${domain}";
      service = "${name}";
      port = 80;
      tlsSecret = "${name}-tls";
      protect = true;
      inherit auth sso;
      glance = {
        name = title;
        icon = "di:${name}";
        description = description;
        id = "${name}";
        parent = "${name}";
        category = "yarr";
      };
    };

    sopsSecrets = [ "pg-${name}-sopssecret" ];
  }
  // lib.optionalAttrs reloader {
    ignoreDifferences = reloaderHelpers.ignoreDifferences;
  };
}
