{ self, ... }: {
  flake.nixosModules.librarium =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      serviceName = "audiobookshelf";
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
      };

      config = mkIf cfg.enable {
        services.audiobookshelf = {
          enable = true;
          package = cfg.package;
          host = cfg.host;
          port = cfg.port;
          user = cfg.user;
          group = cfg.group;
          openFirewall = cfg.openFirewall;
        };

        services.caddy.virtualHosts = {
          "${mkDomain cfg.subdomain}" = {
            extraConfig = mkRevProxyVHost { port = cfg.port; };
          };
        };
      };
    };
}
