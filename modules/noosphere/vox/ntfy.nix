{ self, ... }: {
  flake.nixosModules.vox =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      serviceName = "ntfy-sh";
      inherit (self.lib) mkRevProxyVHost mkDomain;

      baseDomain = config.clan.core.vars.generators."caddy-env".files."domain".value;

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

      ntfyStateDir = "/var/lib/ntfy-sh";
    in
    {
      imports = [ imperiumBase ];

      options.services.imperium.${serviceName} = { };

      config = mkIf cfg.enable {
        services.ntfy-sh = {
          enable = true;
          package = cfg.package;
          # No user/group: nixpkgs runs ntfy-sh as a DynamicUser now and rejects
          # a static one, so imperium's user/group options are unused here.

          settings = {
            base-url = "https://${cfg.subdomain}.${lib.trim baseDomain}";
            listen-http = ":${toString cfg.port}";
            upstream-base-url = "https://ntfy.sh";

            # point ntfy to the writable state dir
            cache-file = "${ntfyStateDir}/cache.db";
            attachment-cache-dir = "${ntfyStateDir}/attachments";
            auth-file = "${ntfyStateDir}/auth.db";
          };
        };

        services.caddy.virtualHosts."${mkDomain cfg.subdomain}" = {
          extraConfig = mkRevProxyVHost { port = cfg.port; };
        };
      };
    };
}
