# Pocket ID single sign-on for web apps without a login of their own, or
# whose own login should sit behind one: oauth2-proxy as Traefik forward auth.
# An app opts in per Ingress with `sso.groups` (_modules/ingress.nix); access
# is decided there, by Pocket ID group. How to use it, the strict email
# check, break-glass and the Pangolin note: ./README.md.
{ ... }: {
  nixidy.envs.prod.apps.sso =
    {
      charts,
      config,
      lib,
      ...
    }:
    let
      namespace = "sso";
      domain = config.noosphere.domain;
      authHost = "auth.${domain}";
      idp = "https://id.${domain}";

      # Logs out of oauth2-proxy (every app at once: the cookie is shared),
      # then ends the session at Pocket ID. oauth2-proxy puts the session's
      # ID token in place of {id_token}. With that hint, Pocket ID revokes
      # the refresh-token session it belongs to, matched by the token's jti,
      # which stays matched across the hourly refreshes (pocket-id/fosite
      # assigns the new jti before storing the rotated refresh token), and
      # skips its "confirm logout" page. Without it, nothing is revoked and
      # a copied cookie keeps refreshing.
      signOutUrl = "https://${authHost}/oauth2/sign_out?rd=${lib.escapeURL "${idp}/api/oidc/end-session?id_token_hint={id_token}"}";

      oidcSecret = "sso-oidc";
      cookieSecret = "sso-oauth2-proxy-cookie";
      secretEnv = name: secret: key: {
        inherit name;
        valueFrom.secretKeyRef = {
          name = secret;
          inherit key;
        };
      };
    in
    {
      applications.sso = {
        inherit namespace;
        createNamespace = true;

        sopsSecrets = [ cookieSecret ];

        helm.releases.oauth2-proxy = {
          chart = charts.oauth2-proxy.oauth2-proxy;
          values = {
            # Both serve: while oauth2-proxy is down, every SSO app is locked
            # out. Sessions are a stateless cookie, so the second replica
            # costs only its memory. The chart adds a PodDisruptionBudget
            # (minAvailable 1) when there is more than one.
            replicaCount = 2;
            # HOM-77: without it no SSO app opens.
            priorityClassName = "platform-critical";
            topologySpreadConstraints = [
              {
                maxSkew = 1;
                topologyKey = "kubernetes.io/hostname";
                whenUnsatisfiable = "DoNotSchedule";
                labelSelector.matchLabels = {
                  "app.kubernetes.io/name" = "oauth2-proxy";
                  "app.kubernetes.io/instance" = "oauth2-proxy";
                };
              }
            ];
            # The SSO trial (2026-12-02): 1m CPU, 7Mi idle. No limits (HOM-52).
            resources.requests = {
              cpu = "10m";
              memory = "32Mi";
            };

            # No chart-made Secret: the credentials come from two Secrets
            # (tofunix's OIDC client, the clan var's cookie key), through
            # extraEnv.
            proxyVarsAsSecrets = false;
            extraEnv = [
              (secretEnv "OAUTH2_PROXY_CLIENT_ID" oidcSecret "client-id")
              (secretEnv "OAUTH2_PROXY_CLIENT_SECRET" oidcSecret "client-secret")
              (secretEnv "OAUTH2_PROXY_COOKIE_SECRET" cookieSecret "cookie-secret")
            ];

            config = {
              # Who gets in is decided per Ingress by group (allowed_groups on
              # each Middleware), never by e-mail domain.
              emailDomains = [ "*" ];
              # Forward auth: nothing is proxied; a request with a valid
              # session is answered 202, one without is sent to Pocket ID.
              upstreams = [ "static://202" ];
            };

            extraArgs = {
              provider = "oidc";
              provider-display-name = "Pocket ID";
              oidc-issuer-url = idp;
              oidc-groups-claim = "groups";
              # Pocket ID issues a refresh token without offline_access (the
              # trial's sessions had one), so the hourly refresh below
              # re-reads the user and their groups. Left out on purpose:
              # README.md "Sessions and logout".
              scope = "openid email profile groups";
              redirect-url = "https://${authHost}/oauth2/callback";
              # Deliberately strict: a user whose e-mail is not marked
              # verified in Pocket ID is refused (403 "email not verified").
              # See README.md. No --insecure-oidc-allow-unverified-email.

              reverse-proxy = "true";
              skip-provider-button = "true";

              # One session for every app under the domain (README.md: the
              # shared-cookie trade-off), and where it may send the browser
              # back to after login and logout (Pocket ID's end-session is
              # under it too).
              cookie-name = "_noosphere_sso";
              cookie-domain = ".${domain}";
              whitelist-domain = ".${domain}";
              cookie-secure = "true";
              cookie-samesite = "lax";
              cookie-expire = "168h";
              cookie-refresh = "1h";

              # Several logins can be open at once. By default they share one
              # CSRF cookie, so an open tab of another app that keeps asking
              # in the background replaced it, and the login ended on "CSRF
              # token mismatch". One cookie per login, the last five kept, and
              # no login (401) for the apps' background calls.
              cookie-csrf-per-request = "true";
              cookie-csrf-per-request-limit = "5";
              api-route = "^/(api|signalr)/";

              # Identity for the apps (X-Auth-Request-*), copied onto the
              # request by the Middlewares the ingress helper writes.
              set-xauthrequest = "true";

              # The client's own Authorization header must reach the app
              # untouched (the Garage web admin sends its token there), and a
              # Bearer is never a login. These are the defaults except
              # pass-basic-auth; spelled out so a chart or default change
              # cannot flip them silently.
              set-authorization-header = "false";
              pass-authorization-header = "false";
              pass-access-token = "false";
              pass-basic-auth = "false";
              skip-jwt-bearer-tokens = "false";
            };
          };
        };

        # auth.<domain> serves only oauth2-proxy's own endpoints (/oauth2/:
        # callback, sign_in, sign_out, start, static). Everything else on it
        # used to reach the catch-all static upstream: a bare sign_out, the
        # error page's "Sign in" (rd=/) or a favicon request started a login
        # that ended on a blank "Authenticated" page on this host. Now the
        # root redirects to Pocket ID's own page, which every user may see
        # (Glance is admins-only), and other paths are Traefik's 404.
        ingresses.sso-auth = {
          inherit namespace;
          host = authHost;
          path = "/oauth2";
          service = "oauth2-proxy";
          port = 80;
          tlsSecret = "sso-auth-tls";
          auth.native = "oauth2-proxy's own /oauth2 endpoints: the SSO login itself";
          glance = {
            name = "Sign out";
            icon = "di:pocket-id";
            description = "Log out of every SSO app and Pocket ID";
            url = signOutUrl;
            id = "sso-sign-out";
            parent = "pocket-id";
            category = "security";
          };
        };
        ingresses.sso-auth-root = {
          inherit namespace;
          host = authHost;
          paths = [
            {
              path = "/";
              pathType = "Exact";
            }
          ];
          # Not reached: the Middleware redirects "/" (with or without a
          # query) before the backend is asked.
          service = "oauth2-proxy";
          port = 80;
          # The certificate is requested by sso-auth.
          issuer = false;
          tlsSecret = "sso-auth-tls";
          auth.public = "only redirects / to Pocket ID's own page, which every user may see";
          annotations."traefik.ingress.kubernetes.io/router.middlewares" =
            "${namespace}-sso-auth-root@kubernetescrd";
        };
        resources.middlewares.sso-auth-root = {
          metadata = { inherit namespace; };
          spec.redirectRegex = {
            # A query too: "/?x" would otherwise fall through to the
            # catch-all and end on the blank page this redirect replaces.
            regex = "^https?://[^/]+/?(\\?.*)?$";
            replacement = "${idp}/";
            permanent = false;
          };
        };
      };
    };
}
