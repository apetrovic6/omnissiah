{ config, ... }:
let
  globalCfg = config;
in
{
  flake.nixosModules.virtualisation =
    {
      config,
      lib,
      ...
    }:
    let
      inherit (lib)
        mkIf
        mkOption
        mkEnableOption
        types
        ;
      cfg = config.services.imperium.virtualisation;
      cfgPodman = cfg.podman;
    in
    {
      options.services.imperium.virtualisation.podman = {
        enable = mkEnableOption "Enable Podman";

        enableDockerSocket = mkOption {
          type = types.bool;
          description = "Make the Podman socket available in place of the Docker socket, so Docker tools can find the Podman socket.";
          default = false;
        };

        enableDockerCompat = mkOption {
          type = types.bool;
          description = "Create an alias mapping docker to podman.";
          default = false;
        };

        enableNvidia = mkOption {
          type = types.bool;
          description = "Enable use of Nvidia GPUs within podman containers. (Uses hardware.nvidia-container-toolkit.enable)";
          default = false;
        };

        socketListenAddress = mkOption {
          type = types.str;
          description = "Interface for receiving TLS connections";
          default = "0.0.0.0";
        };
      };

      config = mkIf cfgPodman.enable {
        virtualisation.podman = {
          enable = true;
          dockerSocket.enable = cfgPodman.enableDockerSocket;
          dockerCompat = cfgPodman.enableDockerCompat;
          autoPrune.enable = false;
          networkSocket.listenAddress = cfgPodman.socketListenAddress;
        };

        hardware.nvidia-container-toolkit.enable = cfgPodman.enableNvidia;
        virtualisation.containers =
          let
            domain = globalCfg.noosphere.domain;
          in
          {
            enable = true;
            # v2 registries.conf: the deprecated `registries.search` renders a v1
            # file, which newer skopeo/podman reject ("must be in v2 format").
            registries.settings = {
              unqualified-search-registries = [
                "docker.io"
                "ghcr.io"
                "quay.io"
              ];
            };
          };

        # docker.io and ghcr.io through zot's pull-through cache, as on the
        # cluster nodes (modules/taghmata/rke2/rke2-registry-cache.nix, HOM-121):
        #   podman pull nginx -> zot.<domain>/docker.io/library/nginx
        # If a mirror fails, podman goes to the registry itself.
        environment.etc."containers/registries.conf.d/zot-mirrors.conf".text =
          let
            zot = "zot.${globalCfg.noosphere.domain}";
          in
          ''
            [[registry]]
            prefix = "docker.io"
            location = "docker.io"

            [[registry.mirror]]
            location = "${zot}/docker.io"

            [[registry]]
            prefix = "ghcr.io"
            location = "ghcr.io"

            [[registry.mirror]]
            location = "${zot}/ghcr.io"
          '';
      };
    };
}
