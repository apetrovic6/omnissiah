# A service built by rust-app-template, run from its image in zot.
#
# The image contract is fixed by the template's pipeline (and checked there by
# `<svc>-image-validate`): entrypoint `/bin/<bin> serve`, uid/gid 10001, the base config baked
# at /etc/<svc>, the bind host already 0.0.0.0, and nothing about the database location. So
# the only things a deployment supplies are the image tag, the port, the database URL and the
# public host:
#
#   - the database URL is CNPG's own `<cluster>-app` secret, mounted as a file and named by
#     APP__DATABASE__URL_FILE (`crates/settings` reads `_FILE` variables). The URL never enters
#     the environment, and nothing is reassembled from parts.
#   - migrations run in an init container (`<bin> migrate`, the same binary), before the server
#     starts. The service takes a Postgres advisory lock, so replicas do not race.
#   - /healthz is liveness and touches nothing; /readyz checks the database and is readiness.
#   - other secret settings (`secretFiles`) follow the database URL's shape: one Secret key
#     mounted as a file, named by `<VAR>_FILE`.
#
# The CNPG cluster itself comes from database-template.nix, its backups from
# garage-object-store.nix, and the bucket/key from garage-operator's cluster-backup.
#
# With `nixkube.package` set (HOM-229), the pod runs that package from the Nix store instead of
# the image: nixkube's `scratch` image (nothing but an empty root), and the package's closure
# mounted read-only at /nix by a nixkube CSI volume, on the one node that runs nixkube. What the
# image bakes in, the template then supplies: the base config from a ConfigMap at
# /etc/<name>/<binary>.toml, the passwd/group entries for the uid, CA roots and zoneinfo as store
# paths in the environment (the volume carries every store path the pod names), the 0.0.0.0 bind
# host and the web bundle's directory. `image`/`tag` stay as the rollback: unset `nixkube.package`
# and the pod is the image again. docs/manual.md "nixkube (HOM-229)".
{ lib, pkgs, ... }:
let
  inherit (lib)
    mkOption
    types
    optional
    optionalAttrs
    ;
  uid = 10001;
  reloaderHelpers = import ../reloader.nix { inherit lib; };
in
{
  templates.rust-service = {
    options = {
      namespace = mkOption {
        type = types.str;
        description = "Namespace the service runs in.";
      };

      image = mkOption {
        type = types.str;
        example = "zot.noosphere.uk/pilot/api";
        description = "Image repository, without a tag.";
      };

      tag = mkOption {
        type = types.str;
        description = ''
          Image tag: the product's full git revision, which is what `just publish::push` tags
          every image with. A rollout is a change to this value.
        '';
      };

      binary = mkOption {
        type = types.str;
        default = "api";
        description = "The service's binary in the image (`/bin/<binary>`), used for `migrate`.";
      };

      port = mkOption {
        type = types.port;
        default = 5000;
        description = "The service's `[application] port`.";
      };

      replicas = mkOption {
        type = types.int;
        default = 1;
      };

      database = {
        cluster = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "pg-pilot";
          description = ''
            The CNPG cluster whose `<cluster>-app` secret holds the connection URL (key `uri`).
            Null for a service without a database: no URL, no migrate init container.
          '';
        };
      };

      host = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "pilot.noosphere.uk";
        description = "Ingress host. Null means cluster-internal only.";
      };

      glance = mkOption {
        type = types.attrsOf types.str;
        default = { };
        example = {
          name = "Pilot";
          description = "rust-app-template pilot";
          category = "dev";
        };
        description = "Glance annotations for the ingress (`glance/<key>`, plus `category`).";
      };

      env = mkOption {
        type = types.attrsOf types.str;
        default = { };
        example = {
          APP__REFLECTION__ENABLED = "false";
        };
        description = "Extra environment variables (configuration overrides, `APP__…`).";
      };

      secretFiles = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              secret = mkOption {
                type = types.str;
                description = "The Secret in the service's namespace.";
              };
              key = mkOption {
                type = types.str;
                description = "The key in that Secret whose value is the setting.";
              };
            };
          }
        );
        default = { };
        example = {
          APP__AUTH__COOKIE_KEY = {
            secret = "pilot-cookie-key";
            key = "cookie-key";
          };
        };
        description = ''
          Secret settings, each read from one Secret key mounted as a file and named by
          `<VAR>_FILE` (`crates/settings` reads `_FILE` variables), so the value never enters
          the environment. Mounted in the migrate init container too: it loads the same config.
        '';
      };

      nixkube = {
        package = mkOption {
          type = types.nullOr types.package;
          default = null;
          example = lib.literalExpression "self.inputs.pilot.packages.x86_64-linux.api";
          description = ''
            Run this package from the Nix store through nixkube instead of the image. Its
            `bin/<binary>` is the command. Only its store path reaches the render (string context
            discarded): the closure must already be in ncps, where nixkube's node fetches it.
          '';
        };

        node = mkOption {
          type = types.str;
          default = "luna";
          description = "The node that runs nixkube (`apps/enginarium/nixkube`); the pod is pinned to it.";
        };

        image = mkOption {
          type = types.str;
          # scratch 1.0.2, the digest the vendored nixkube render pins (apps/enginarium/nixkube).
          default = "ghcr.io/nixidae/nixkube/scratch@sha256:f75e07b74e2e1948063c68eff2799d7cc88912c8d667f5bf0b79a732868577bf";
          description = "nixkube's scratch image: an empty root with /etc, /tmp, /proc and the like.";
        };

        baseConfig = mkOption {
          type = types.nullOr types.path;
          default = null;
          example = lib.literalExpression ''"''${self.inputs.pilot}/services/api/config/api.toml"'';
          description = ''
            The service's committed base config, the file the image bakes at
            /etc/<name>/<binary>.toml. Read at evaluation, from the same source revision as the
            package.
          '';
        };

        webDir = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "share/api/web";
          description = "The web bundle inside the package, as `APP__WEB__DIR`. Null for none.";
        };
      };

      resources = mkOption {
        type = types.attrs;
        default = {
          requests = {
            cpu = "25m";
            memory = "64Mi";
          };
          limits.memory = "256Mi";
        };
      };

      reloader = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Opt in to Reloader (HOM-100): put `reloader.stakater.com/auto: "true"` on the
          Deployment's own metadata so Reloader rolls it when a Secret/ConfigMap it reads
          changes data. Adding the annotation restarts nothing by itself. The application
          must also ignore the reload annotation for ArgoCD (_modules/reloader.nix
          `ignoreDifferences`); this template only renders resources, so it cannot set that.
        '';
      };
    };

    output =
      {
        name,
        config,
        ...
      }:
      let
        cfg = config;
        labels = {
          "app.kubernetes.io/name" = name;
          "app.kubernetes.io/component" = "server";
        };
        hasDatabase = cfg.database.cluster != null;

        # nixkube (HOM-229): the package from the store, under the scratch image.
        nk = cfg.nixkube;
        onNixkube = nk.package != null;
        # The path only: a render must not build or fetch the package. nixkube's node fetches it
        # from ncps when the pod starts.
        storePath = drv: builtins.unsafeDiscardStringContext (toString drv);
        package = storePath nk.package;
        program = if onNixkube then "${package}/bin/${cfg.binary}" else "/bin/${cfg.binary}";
        configDir = "/etc/${name}";
        etcConfigMap = "${name}-nixkube-etc";
        # What the image's own config and extraCommands provide (rust-app-template
        # nix/pipeline/pipeline.nix `serviceImage`): the same uid entries, the same base config.
        etcData = {
          passwd = "app:x:${toString uid}:${toString uid}:app:/nonexistent:/sbin/nologin\n";
          group = "app:x:${toString uid}:\n";
          "${cfg.binary}.toml" = builtins.readFile nk.baseConfig;
        };
        nixMount = {
          name = "nix";
          mountPath = "/nix";
          # The volume has the store in its `nix` directory (nixkube docs/guides/csi.md).
          subPath = "nix";
          readOnly = true;
        };
        etcMounts = [
          {
            name = "nixkube-etc";
            mountPath = "/etc/passwd";
            subPath = "passwd";
            readOnly = true;
          }
          {
            name = "nixkube-etc";
            mountPath = "/etc/group";
            subPath = "group";
            readOnly = true;
          }
          {
            name = "nixkube-etc";
            mountPath = "${configDir}/${cfg.binary}.toml";
            subPath = "${cfg.binary}.toml";
            readOnly = true;
          }
        ];
        nixkubeMounts = optional onNixkube nixMount ++ lib.optionals onNixkube etcMounts;
        nixkubeEnv = optionalAttrs onNixkube (
          {
            APP_CONFIG_DIR = configDir;
            APP__APPLICATION__HOST = "0.0.0.0";
            SSL_CERT_FILE = "${storePath pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
            TZDIR = "${storePath pkgs.tzdata}/share/zoneinfo";
          }
          // optionalAttrs (nk.webDir != null) {
            APP__WEB__DIR = "${package}/${nk.webDir}";
          }
        );

        image = if onNixkube then nk.image else "${cfg.image}:${cfg.tag}";

        dbMount = {
          name = "database";
          mountPath = "/run/secrets/database";
          readOnly = true;
        };
        tmpMount = {
          name = "tmp";
          mountPath = "/tmp";
        };

        # One read-only volume per secret setting, at /run/secrets/<volume>/<key>.
        secretVolumeName = var: "secret-${lib.toLower (lib.replaceStrings [ "_" ] [ "-" ] var)}";
        secretMounts = lib.mapAttrsToList (var: _: {
          name = secretVolumeName var;
          mountPath = "/run/secrets/${secretVolumeName var}";
          readOnly = true;
        }) cfg.secretFiles;
        secretVolumes = lib.mapAttrsToList (var: s: {
          name = secretVolumeName var;
          secret = {
            secretName = s.secret;
            items = [
              {
                inherit (s) key;
                path = s.key;
              }
            ];
            defaultMode = 288; # 0440
          };
        }) cfg.secretFiles;

        containerSecurity = {
          allowPrivilegeEscalation = false;
          readOnlyRootFilesystem = true;
          runAsNonRoot = true;
          runAsUser = uid;
          runAsGroup = uid;
          capabilities.drop = [ "ALL" ];
        };

        env = lib.mapAttrsToList (name: value: { inherit name value; }) (
          optionalAttrs hasDatabase {
            APP__DATABASE__URL_FILE = "${dbMount.mountPath}/uri";
          }
          // lib.mapAttrs' (
            var: s: lib.nameValuePair "${var}_FILE" "/run/secrets/${secretVolumeName var}/${s.key}"
          ) cfg.secretFiles
          // nixkubeEnv
          // cfg.env
        );

        probe = path: {
          httpGet = {
            inherit path;
            port = "http";
          };
          periodSeconds = 10;
          timeoutSeconds = 3;
        };
      in
      {
        deployments.${name} = {
          metadata = {
            inherit (cfg) namespace;
            inherit labels;
          }
          // optionalAttrs cfg.reloader {
            annotations = reloaderHelpers.autoAnnotation;
          };
          spec = {
            inherit (cfg) replicas;
            selector.matchLabels = labels;
            template = {
              metadata = {
                inherit labels;
              }
              // optionalAttrs onNixkube {
                # subPath mounts of a ConfigMap never update: a changed base config rolls the pod.
                annotations."checksum/nixkube-etc" = builtins.hashString "sha256" (builtins.toJSON etcData);
              };
              spec = {
                nodeSelector = lib.mkIf onNixkube { "kubernetes.io/hostname" = nk.node; };
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = uid;
                  runAsGroup = uid;
                  fsGroup = uid;
                  seccompProfile.type = "RuntimeDefault";
                };

                initContainers = optional hasDatabase {
                  name = "migrate";
                  inherit image env;
                  # The entrypoint is `/bin/<bin> serve`; migrate is the same binary.
                  command = [
                    program
                    "migrate"
                  ];
                  volumeMounts = [
                    dbMount
                    tmpMount
                  ]
                  ++ secretMounts
                  ++ nixkubeMounts;
                  securityContext = containerSecurity;
                };

                containers = [
                  {
                    name = "server";
                    inherit image env;
                    # The image's entrypoint, spelled out: scratch has none.
                    command = lib.mkIf onNixkube [
                      program
                      "serve"
                    ];
                    ports = [
                      {
                        name = "http";
                        containerPort = cfg.port;
                      }
                    ];
                    # A slow first start is not a dead process: give it a minute before
                    # liveness can restart it.
                    startupProbe = probe "/healthz" // {
                      failureThreshold = 6;
                    };
                    livenessProbe = probe "/healthz";
                    readinessProbe = probe "/readyz";
                    volumeMounts = optional hasDatabase dbMount ++ [ tmpMount ] ++ secretMounts ++ nixkubeMounts;
                    securityContext = containerSecurity;
                    inherit (cfg) resources;
                  }
                ];

                volumes =
                  optional hasDatabase {
                    name = "database";
                    secret = {
                      secretName = "${cfg.database.cluster}-app";
                      items = [
                        {
                          key = "uri";
                          path = "uri";
                        }
                      ];
                      defaultMode = 288; # 0440
                    };
                  }
                  ++ [
                    {
                      name = "tmp";
                      emptyDir.sizeLimit = "64Mi";
                    }
                  ]
                  ++ secretVolumes
                  ++ lib.optionals onNixkube [
                    {
                      name = "nix";
                      csi = {
                        driver = "nixkube";
                        readOnly = true;
                        volumeAttributes.x86_64-linux = package;
                      };
                    }
                    {
                      name = "nixkube-etc";
                      configMap = {
                        name = etcConfigMap;
                        defaultMode = 292; # 0444
                      };
                    }
                  ];
              };
            };
          };
        };

        configMaps = optionalAttrs onNixkube {
          ${etcConfigMap} = {
            metadata = {
              inherit (cfg) namespace;
              inherit labels;
            };
            data = etcData;
          };
        };

        services.${name} = {
          metadata = {
            inherit (cfg) namespace;
            inherit labels;
          };
          spec = {
            selector = labels;
            ports = [
              {
                name = "http";
                port = 80;
                targetPort = "http";
              }
            ];
          };
        };

        ingresses = optionalAttrs (cfg.host != null) {
          ${name} = {
            metadata = {
              inherit (cfg) namespace;
              annotations = {
                "traefik.ingress.kubernetes.io/router.entrypoints" = "websecure";
                "cert-manager.io/cluster-issuer" = "letsencrypt-cloudflare";
              }
              // optionalAttrs (cfg.glance != { }) (
                {
                  "glance/id" = name;
                  "glance/url" = "https://${cfg.host}";
                }
                // lib.mapAttrs' (
                  k: v: lib.nameValuePair (if k == "category" then "category" else "glance/${k}") v
                ) cfg.glance
              );
            };
            spec = {
              ingressClassName = "traefik";
              rules = [
                {
                  inherit (cfg) host;
                  http.paths = [
                    {
                      path = "/";
                      pathType = "Prefix";
                      backend.service = {
                        inherit name;
                        port.name = "http";
                      };
                    }
                  ];
                }
              ];
              tls = [
                {
                  secretName = "${name}-tls";
                  hosts = [ cfg.host ];
                }
              ];
            };
          };
        };
      };
  };
}
