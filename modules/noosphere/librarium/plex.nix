{ self, ... }: {
  flake.nixosModules.librarium =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      serviceName = "plex";
      inherit (self.lib) mkRevProxyVHost mkDomain;

      imperiumBase = self.lib.mkImperiumService {
        inherit lib pkgs;
        name = serviceName;
      };

      inherit (lib)
        mkIf
        mkOption
        mkEnableOption
        types
        mkPackageOption
        ;
      cfg = config.services.imperium.${serviceName};
    in
    {
      imports = [
        imperiumBase
      ];

      options.services.imperium.${serviceName} = {
        accelerationDevices = mkOption {
          type = types.listOf types.str;
          default = [ "*" ];
          description = "Devices that Plex can use for transcoding etc.";
        };
      };

      config = mkIf cfg.enable {
        services.plex = {
          enable = true;
          package = cfg.package;
          user = cfg.user;
          group = cfg.group;
          openFirewall = cfg.openFirewall;
          accelerationDevices = cfg.accelerationDevices;
        };

        # environment.persistence."/persist".directories = ["/var/lib/plex"];

        services.caddy.virtualHosts = {
          "${mkDomain cfg.subdomain}" = {
            extraConfig = mkRevProxyVHost { port = cfg.port; };
          };
        };
      };
    };
}
