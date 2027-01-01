{ self, ... }: {
  nixidy.envs.prod.apps.glances =
    {
      config,
      lib,
      pkgs,
      charts,
      vars,
      cartographa,
      ...
    }:
    let
      namespace = "glance";
      domain = config.noosphere.domain;
      labels = {
        app = "glance";
      };
      cfgDir = ./_config;

      yaml = pkgs.formats.yaml { };

      # SopsSecrets produced by the clan vars generators in
      # modules/taghmata/reliquary/glance/default.nix, one per token. Each is
      # absent until `clan vars generate` has run for it, so only the ones whose
      # var exists are applied and mounted (envFrom), and a page emits a widget
      # that interpolates one of these variables only when `secrets.<name>` is
      # true. A missing variable would abort the whole Glance config; a missing
      # var instead renders exactly as before.
      #   glance-secrets            GLANCE_GITHUB_TOKEN (home.yml releases)
      #   glance-pangolin           GLANCE_PANGOLIN_API_KEY
      #   glance-homeassistant      GLANCE_HOMEASSISTANT_TOKEN
      widgetSecrets = lib.filter (name: builtins.pathExists (vars.shared name name)) [
        "glance-secrets"
        "glance-pangolin"
        "glance-homeassistant"
      ];
      hasSecret = name: lib.elem name widgetSecrets;

      # GLANCE_NOOSPHERE_FORGE_TOKEN is not a clan var: tofunix mints
      # glance-reader's token on forge.noosphere.uk and writes the
      # `glance-forgejo-noosphere` Secret itself
      # (modules/taghmata/_tofunix/scriptorium/forge-noosphere.nix). It does so
      # once the account's password var exists, so that var is the flag here;
      # apply tofunix before this renders, or the Hermes card's variable is
      # missing. The envFrom is optional, so the pod itself never waits on it.
      hasNoosphereForgeToken = builtins.pathExists (
        vars.shared "tofunix-glance-reader-noosphere-password" "tofunix-glance-reader-noosphere-password"
      );
      hasGithubToken = hasSecret "glance-secrets";
      secrets = {
        pangolin = hasSecret "glance-pangolin";
        homeassistant = hasSecret "glance-homeassistant";
        noosphereForge = hasNoosphereForgeToken;
      };

      # Tiles for the services outside the cluster, on the Services page
      # (./_config/services.nix), as { <category> = [ <tile> ... ]; }, each list
      # sorted by name. Three sources, all typed as
      # modules/rites/_dashboard-entry.nix, each entry tagged with its host:
      #
      # - `imperium.dashboard` of every NixOS machine, declared next to each
      #   service (modules/rites/dashboard.nix). No machine reads nixidy output,
      #   so reading them here cannot cycle; `or` covers machines without the
      #   module (alfrost).
      # - ./_devices.nix: devices with no NixOS config (router, NAS, Proxmox).
      # - Every Ingress of this env that routes to a clan machine (`outside`,
      #   _modules/ingress.nix) and carries glance annotations. glance-k8s lists
      #   only workloads, so these would otherwise never appear (Hermes).
      # - `glance.tiles` (declared below): cluster services an app draws as a
      #   tile here rather than through glance-k8s, so they can share a card
      #   with outside services (Forgejo (Noosphere) next to Forgejo (Cerberus)).
      dashboardEntry = import ../../../../../rites/_dashboard-entry.nix { inherit lib; };

      typed =
        entries:
        (lib.evalModules {
          modules = [
            {
              options.entries = lib.mkOption { type = lib.types.attrsOf dashboardEntry; };
              config.entries = entries;
            }
          ];
        }).config.entries;

      fromMachines = lib.concatLists (
        lib.mapAttrsToList (
          host: machine:
          map (e: e // { inherit host; }) (lib.attrValues (machine.config.imperium.dashboard or { }))
        ) self.nixosConfigurations
      );

      fromDevices = map (e: e // { host = "LAN"; }) (
        lib.attrValues (typed (import ./_devices.nix { inherit cartographa; }))
      );

      fromClusterTiles = map (e: e // { host = "cluster"; }) (lib.attrValues config.glance.tiles);

      fromOutsideIngresses = lib.concatLists (
        lib.mapAttrsToList (
          _: app:
          lib.mapAttrsToList (
            n: ingress:
            (typed {
              ${n} = {
                title = ingress.glance.name;
                inherit (ingress.glance) icon description category;
                url = if ingress.glance.url != null then ingress.glance.url else "https://${ingress.host}";
              };
            }).${n}
            // {
              host = ingress.outside;
            }
          ) (lib.filterAttrs (_: i: i.outside != null && i.glance != null) (app.ingresses or { }))
        ) config.applications
      );

      # Glance's own icon shorthands (internal/glance/config-fields.go,
      # v0.8.8), resolved here because a custom-api template has no icon
      # helper. si: and mdi: are monochrome, so they get Glance's flat-icon
      # (auto-invert) class.
      resolveIcon =
        value:
        let
          autoInvert = lib.hasPrefix "auto-invert " value;
          v = lib.removePrefix "auto-invert " value;
          parts = builtins.match "([a-z]+):([^.]+)(\\.([a-z]+))?" v;
          prefix = lib.elemAt parts 0;
          base = lib.elemAt parts 1;
          ext =
            let
              e = lib.elemAt parts 3;
            in
            if
              lib.elem e [
                "png"
                "webp"
              ]
            then
              e
            else
              "svg";
          cdn = "https://cdn.jsdelivr.net";
          byPrefix = {
            si = {
              url = "${cdn}/npm/simple-icons@latest/icons/${base}.svg";
              flat = true;
            };
            di = {
              url = "${cdn}/gh/homarr-labs/dashboard-icons/${ext}/${base}.${ext}";
              flat = false;
            };
            mdi = {
              url = "${cdn}/npm/@mdi/svg@latest/svg/${base}.svg";
              flat = true;
            };
            sh = {
              url = "${cdn}/gh/selfhst/icons@main/${ext}/${base}.${ext}";
              flat = false;
            };
          };
          resolved =
            if parts != null && byPrefix ? ${prefix} then
              byPrefix.${prefix}
            else
              {
                url = v;
                flat = false;
              };
        in
        resolved // { flat = resolved.flat || autoInvert; };

      # Entry -> the item the tile template (services.nix) reads. Plain keys:
      # a Go template cannot address map keys with dashes.
      toTile =
        e:
        let
          icon = resolveIcon e.icon;
        in
        {
          name = e.title;
          inherit (e) url description host;
          check = if e.checkUrl != null then e.checkUrl else e.url;
          insecure = e.allowInsecure;
          acceptjson = e.acceptJson;
          alt = e.altStatusCodes;
          icon = icon.url;
          inherit (icon) flat;
        };

      serviceTiles = lib.mapAttrs (_: es: map toTile (lib.sortOn (e: lib.toLower e.title) es)) (
        lib.groupBy (e: e.category) (
          fromMachines ++ fromDevices ++ fromOutsideIngresses ++ fromClusterTiles
        )
      );

      # Home Assistant names a YAML utility_meter's entity after its `name`,
      # slugified (homeassistant.util.slugify: lower case, every run of other
      # characters one "_", trimmed), not after its key: cerberus's
      # `ugala_bugala_energy_daily` named "cerberus energy today" is
      # sensor.cerberus_energy_today. Derived here from cerberus's own config
      # (machines/cerberus/home-assistant.nix), so the Power card follows a
      # rename there, keyed by the meter's YAML key. HA transliterates
      # non-ASCII first; this does not, so such a name is refused.
      haSlug =
        name:
        assert lib.assertMsg (builtins.match "[ -~]*" name != null)
          "glance: Home Assistant meter name '${name}' is not plain ASCII; extend haSlug (HA transliterates it)";
        lib.concatStringsSep "_" (
          lib.filter (part: builtins.isString part && part != "") (
            builtins.split "[^a-z0-9]+" (lib.toLower name)
          )
        );
      haEnergyToday = lib.mapAttrs (_: meter: "sensor.${haSlug meter.name}") (
        self.nixosConfigurations.cerberus.config.services.home-assistant.config.utility_meter or { }
      );

      importConfig =
        name:
        (import ./_config/${name}.nix {
          inherit domain;
          inherit lib;
          inherit hasGithubToken;
          inherit secrets;
          inherit serviceTiles;
          inherit haEnergyToday;
          # Services discovers the same links via the Observability Ingress annotations.
          vmUiLinks =
            lib.mapAttrsToList
              (_: ingress: {
                title = ingress.glance.name;
                inherit (ingress.glance) url icon;
              })
              (
                lib.filterAttrs (_: ingress: ingress.glance != null) config.applications.victoria-metrics.ingresses
              );
          # Plain data shared with tofunix (its grants and forks for Hermes).
          hermesRepos = import ../../../../_tofunix/scriptorium/_hermes-repos.nix;
        }).${name};

      mkConfigFile =
        fileNameToGenerate: configFile: yaml.generate fileNameToGenerate (importConfig configFile);

      # pkgs.formats.yaml emits a "%YAML 1.1" directive plus a "---" document start.
      # glance splices $include'd files into the middle of glance.yml, where a
      # directive is not a valid token ("found character that cannot start any
      # token"), so drop the header before embedding.
      readPage = file: lib.removePrefix "%YAML 1.1\n---\n" (builtins.readFile file);

      # Shared by the main page and the family page.
      image = "glanceapp/glance:v0.8.9";

      familyLabels.app = "glance-family";

      # What the family page shows (./_family.nix): every entry and Ingress with a
      # `family` line, and `glance.familyTiles` (declared below), by name.
      familyTiles = lib.sortOn (t: lib.toLower t.name) (
        map
          (e: {
            name = e.title;
            inherit (e) url family category;
            icon = (resolveIcon e.icon).url;
          })
          (
            lib.filter (e: e.family != null) (
              fromMachines ++ fromClusterTiles ++ lib.attrValues config.glance.familyTiles
            )
          )
        ++ lib.concatMap (
          app:
          map
            (ingress: {
              inherit (ingress.glance) name family category;
              url = if ingress.glance.url != null then ingress.glance.url else "https://${ingress.host}";
              icon = (resolveIcon ingress.glance.icon).url;
            })
            (
              lib.filter (i: i.glance != null && i.glance.family != null) (lib.attrValues (app.ingresses or { }))
            )
        ) (lib.attrValues config.applications)
      );
      familyFile = yaml.generate "glance.yml" (
        import ./_family.nix {
          inherit lib;
          tiles = familyTiles;
        }
      );

      servicesFile = mkConfigFile "services.yml" "services";
      homeFile = mkConfigFile "home.yml" "home";
      homelabFile = mkConfigFile "homelab.yml" "homelab";
    in
    {
      applications.glance = {
        inherit namespace;

        createNamespace = true;

        # The age-encrypted SopsSecrets the sops-secrets-operator turns into
        # in-cluster Secrets of the same names. Only those whose var exists.
        yamls = map (name: builtins.readFile (vars.shared name name)) widgetSecrets;

        resources.configMaps.glance-config = {
          data = {
            "glance.yml" = builtins.readFile (cfgDir + "/glance.yml");
            "home.yml" = readPage homeFile;
            "services.yml" = readPage servicesFile;
            "homelab.yml" = readPage homelabFile;
          };
        };

        ingresses.glance-ip-root = {
          inherit namespace;
          host = "glance.${domain}";
          service = "glance";
          port = 80;
          tlsSecret = "glance-tls";
          # It lists every internal service: Pocket ID admins only
          # (apps/pharos/sso). Its widgets and extensions (glance-k8s) are
          # fetched server-side by the pod, not through this Ingress.
          sso.groups = [ "admin" ];
        };

        resources.deployments.glance = {
          metadata.labels = labels;
          spec = {
            replicas = 1;
            selector.matchLabels = labels;

            template = {
              metadata.labels = labels;
              spec = {
                inherit (import ../../_pve2-pool.nix) tolerations affinity;
                priorityClassName = "best-effort-apps";
                volumes = [
                  {
                    name = "glance-config";
                    configMap.name = "glance-config";
                  }

                  {
                    name = "glance-assets";
                    emptyDir.sizeLimit = "500Mi";
                  }
                ];
                containers = [
                  {
                    name = "glance";
                    inherit image;
                    ports = [
                      {
                        containerPort = 8080;
                        name = "http";
                      }
                    ];

                    volumeMounts = [
                      {
                        name = "glance-config";
                        mountPath = "/app/config";
                      }

                      {
                        name = "glance-assets";
                        mountPath = "/app/assets";
                      }
                    ];
                    # 7-day usage: memory p95 25.0 Mi / max 35.2 Mi, CPU p90
                    # 0.0005 cores. Request keeps it out of BestEffort.
                    resources.requests = {
                      cpu = "5m";
                      memory = "32Mi";
                    };
                    # Each existing token Secret, as environment variables
                    # (see widgetSecrets above).
                    envFrom =
                      map (name: { secretRef.name = name; }) widgetSecrets
                      ++ lib.optional hasNoosphereForgeToken {
                        secretRef = {
                          name = "glance-forgejo-noosphere";
                          optional = true;
                        };
                      };
                  }
                ];
              };
            };
          };
        };

        resources.services.glance = {
          # metadata = {};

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

      # The family page (./_family.nix). Its own application, so the main page's
      # secrets and Pocket ID rule stay away from it.
      applications.glance-family = {
        inherit namespace;
        # The glance application creates it.
        createNamespace = false;

        resources.configMaps.glance-family-config.data."glance.yml" = readPage familyFile;

        ingresses.glance-family = {
          inherit namespace;
          host = "home.${domain}";
          service = "glance-family";
          port = 80;
          tlsSecret = "glance-family-tls";
          auth.public = "links only; every app behind them has its own login (owner, 2026-12-31)";
        };

        resources.deployments.glance-family = {
          metadata.labels = familyLabels;
          spec = {
            replicas = 1;
            selector.matchLabels = familyLabels;
            template = {
              metadata = {
                labels = familyLabels;
                # Glance reads a changed file by itself, but a mounted ConfigMap
                # changes through a symlink; restart instead of relying on that.
                annotations."checksum/config" = builtins.hashFile "sha256" familyFile;
              };
              spec = {
                inherit (import ../../_pve2-pool.nix) tolerations affinity;
                priorityClassName = "best-effort-apps";
                automountServiceAccountToken = false;
                volumes = [
                  {
                    name = "config";
                    configMap.name = "glance-family-config";
                  }
                ];
                containers = [
                  {
                    name = "glance";
                    inherit image;
                    ports = [
                      {
                        containerPort = 8080;
                        name = "http";
                      }
                    ];
                    volumeMounts = [
                      {
                        name = "config";
                        mountPath = "/app/config";
                      }
                    ];
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      capabilities.drop = [ "ALL" ];
                      runAsNonRoot = true;
                      runAsUser = 65534;
                      readOnlyRootFilesystem = true;
                      seccompProfile.type = "RuntimeDefault";
                    };
                    # The main instance peaks at 35 Mi with far more on its pages.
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

        resources.services.glance-family.spec = {
          type = "ClusterIP";
          selector = familyLabels;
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

      applications.glance-k8s = {
        inherit namespace;

        # The chart has no priorityClassName value; patch the pod spec.
        resources.deployments.glance-k8s.spec.template.spec.priorityClassName = "best-effort-apps";

        helm.releases.glance-k8s = {
          chart = charts.lukasdietrich.glance-k8s;
          values = {
            inherit (import ../../_pve2-pool.nix) tolerations affinity;
            # 7-day usage: memory p95 25.3 Mi / max 48.2 Mi, CPU p90 0.0007
            # cores. Request keeps it out of BestEffort.
            resources.requests = {
              cpu = "5m";
              memory = "32Mi";
            };
          };
        };
      };
    };

  # `glance.tiles.<name>`, an option of the whole env: a cluster app declares
  # its Services tile here (same fields as modules/rites/_dashboard-entry.nix)
  # to have it drawn by the tile template instead of glance-k8s. Such an app
  # leaves the glance annotations off its Ingress, or it would show twice.
  nixidy.envs.prod.modules = [
    (
      { lib, ... }:
      {
        options.glance.tiles = lib.mkOption {
          type = lib.types.attrsOf (import ../../../../../rites/_dashboard-entry.nix { inherit lib; });
          default = { };
          description = "Cluster services drawn as tiles on the Glance Services page.";
        };
        # For an app whose chart makes its Ingress, so that `ingresses.<name>.glance.family`
        # is not there to set (Karakeep).
        options.glance.familyTiles = lib.mkOption {
          type = lib.types.attrsOf (import ../../../../../rites/_dashboard-entry.nix { inherit lib; });
          default = { };
          description = "Cluster services shown on the family page only; each sets `family`.";
        };
      }
    )
  ];

}
