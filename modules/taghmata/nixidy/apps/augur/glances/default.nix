{ self, ... }: {
  nixidy.envs.prod.apps.glances =
    {
      config,
      lib,
      pkgs,
      charts,
      vars,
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

      importConfig =
        name:
        (import ./_config/${name}.nix {
          inherit domain;
          inherit lib;
          inherit hasGithubToken;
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
