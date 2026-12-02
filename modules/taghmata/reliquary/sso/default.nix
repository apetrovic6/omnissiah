# The SSO's one generated secret (nixidy app sso, oauth2-proxy).
{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # oauth2-proxy encrypts its session cookie with this. It must decode to
      # exactly 16, 24 or 32 bytes: 32 random bytes as base64url (44 chars).
      # Regenerating it logs everyone out of every SSO app.
      sso-oauth2-proxy-cookie = {
        namespace = "sso";
        setup = ''
          secret="$(openssl rand -base64 32 | tr -- '+/' '-_')"
        '';
        runtimeInputs = [ pkgs.openssl ];
        data.cookie-secret = "$secret";
      };
    };
  };
}
