{ self, ... }:
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      sso-kanidm-oauth2-proxy-cookie = {
        namespace = "kanidm";
        setup = ''
          secret="$(openssl rand -base64 32 | tr -- '+/' '-_')"
        '';
        runtimeInputs = [ pkgs.openssl ];
        data.cookie-secret = "$secret";
      };
    };
  };
}
