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

      # Produced by the clan vars generator in
      # modules/taghmata/reliquary/glance/default.nix.
      # Absent until `clan vars generate` has been run, so every consumer below is
      # guarded by pathExists: without the secret the deployment renders exactly as
      # it did before (unauthenticated GitHub calls) rather than failing to eval.
      githubTokenVarFile = vars.shared "glance-secrets" "glance-secrets";
      hasGithubToken = builtins.pathExists githubTokenVarFile;

      # The Homelab page (./_config/homelab.nix): services outside the cluster,
      # as { <group> = [ <monitor site> ... ]; }, each list sorted by title.
      # Three sources, all typed as modules/rites/_dashboard-entry.nix:
      #
      # - `imperium.dashboard` of every NixOS machine, declared next to each
      #   service (modules/rites/dashboard.nix). No machine reads nixidy output,
      #   so reading them here cannot cycle; `or` covers machines without the
      #   module (alfrost).
      # - ./_devices.nix: devices with no NixOS config (router, NAS, Proxmox).
      # - Every Ingress of this env that routes to a clan machine (`outside`,
      #   _modules/ingress.nix) and carries glance annotations. glance-k8s lists
      #   only workloads, so these never appear on the Services page (Hermes).
      dashboardEntry = import ../../../../../rites/_dashboard-entry.nix { inherit lib; };

      fromMachines = lib.concatLists (
        lib.mapAttrsToList (
          host: machine:
          map (e: e // { group = if e.group != null then e.group else host; }) (
            lib.attrValues (machine.config.imperium.dashboard or { })
          )
        ) self.nixosConfigurations
      );

      fromDevices =
        lib.attrValues
          (lib.evalModules {
            modules = [
              {
                options.devices = lib.mkOption { type = lib.types.attrsOf dashboardEntry; };
                config.devices = import ./_devices.nix { inherit cartographa; };
              }
            ];
          }).config.devices;

      fromOutsideIngresses = lib.concatLists (
        lib.mapAttrsToList (
          _: app:
          lib.mapAttrsToList (_: ingress: {
            title = ingress.glance.name;
            url = if ingress.glance.url != null then ingress.glance.url else "https://${ingress.host}";
            checkUrl = null;
            inherit (ingress.glance) icon;
            group = ingress.outside;
            timeout = null;
            allowInsecure = false;
            altStatusCodes = [ ];
          }) (lib.filterAttrs (_: i: i.outside != null && i.glance != null) (app.ingresses or { }))
        ) config.applications
      );

      # Option names -> Glance's monitor site keys; unset ones are left out so
      # Glance's own defaults apply.
      toSite =
        e:
        lib.filterAttrs (_: v: v != null && v != false && v != [ ]) {
          inherit (e) title url icon;
          check-url = e.checkUrl;
          inherit (e) timeout;
          allow-insecure = e.allowInsecure;
          alt-status-codes = e.altStatusCodes;
        };

      homelabSites = lib.mapAttrs (_: es: map toSite (lib.sortOn (e: lib.toLower e.title) es)) (
        lib.groupBy (e: e.group) (fromMachines ++ fromDevices ++ fromOutsideIngresses)
      );

      importConfig =
        name:
        (import ./_config/${name}.nix {
          inherit domain;
          inherit lib;
          inherit hasGithubToken;
          inherit homelabSites;
        }).${name};

      mkConfigFile =
        fileNameToGenerate: configFile: yaml.generate fileNameToGenerate (importConfig configFile);

      # pkgs.formats.yaml emits a "%YAML 1.1" directive plus a "---" document start.
      # glance splices $include'd files into the middle of glance.yml, where a
      # directive is not a valid token ("found character that cannot start any
      # token"), so drop the header before embedding.
      readPage = file: lib.removePrefix "%YAML 1.1\n---\n" (builtins.readFile file);

      servicesFile = mkConfigFile "services.yml" "services";
      homeFile = mkConfigFile "home.yml" "home";
      homelabFile = mkConfigFile "homelab.yml" "homelab";
    in
    {
      applications.glance = {
        inherit namespace;

        createNamespace = true;

        # The age-encrypted SopsSecret the sops-secrets-operator turns into the
        # in-cluster `glance-secrets` Secret. Only emitted once the var exists.
        yamls = lib.optionals hasGithubToken [
          (builtins.readFile githubTokenVarFile)
        ];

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
        };

        resources.deployments.glance = {
          metadata.labels = labels;
          spec = {
            replicas = 1;
            selector.matchLabels = labels;

            template = {
              metadata.labels = labels;
              spec = {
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
                    image = "glanceapp/glance:v0.8.8";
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
                    # Materialised from the glance-secrets SopsSecret by the
                    # sops-secrets-operator. Exposes GLANCE_GITHUB_TOKEN, which
                    # home.yml interpolates into the releases widget's `token`.
                    envFrom = lib.optionals hasGithubToken [
                      {
                        secretRef.name = "glance-secrets";
                      }
                    ];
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

      applications.glance-k8s = {
        inherit namespace;

        helm.releases.glance-k8s = {
          chart = charts.lukasdietrich.glance-k8s;
          values = {
            image = {
              repository = "ghcr.io/lukasdietrich/glance-k8s/glance-k8s";
              # The chart comes from the flake input (its Chart.yaml says
              # v0.0.0), so the image tag is pinned here; keep it in step
              # with the input's release.
              tag = "v0.5.9";
            };
          };
        };
      };
    };

  perSystem = { ... }: {
    nixidy.charts."lukasdietrich/glance-k8s" = "${self.inputs.glance-k8s}/charts/glance-k8s";
  };
}
