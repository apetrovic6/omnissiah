# A throwaway, side-by-side trial of two forward-auth services with Pocket ID:
# oauth2-proxy and tinyauth, each in front of the same header-echoing backend
# (traefik/whoami). It exists to choose one for the admin UIs that have no
# login of their own (the Garage web admin first). Plan and test checklist:
# ~/.herdr/notes/sso-trial-plan.md.
#
# The hard requirement is that a client's own `Authorization: Bearer ...`
# header (the Garage UI sends its admin token that way) reaches the backend
# untouched, so neither auth service may set Authorization and no Middleware
# copies it back from the auth response.
#
# Everything sits under sso.<domain>, and both tools put their session cookie
# on .sso.<domain>, so trial cookies never reach the real apps. LAN/VPN only:
# Blocky resolves the names to Traefik, and Pangolin has no resource for them.
#
# Removal: delete this directory and reliquary/sso-trial (+ its var, then
# `clan vars fix`), drop the sso_trial_* clients and group from
# _tofunix/pharos, tofunix apply, and delete the namespace by hand after the
# merge (removing an ArgoCD app orphans its objects).
{ ... }: {
  nixidy.envs.prod.apps.sso-trial =
    {
      charts,
      config,
      lib,
      ...
    }:
    let
      namespace = "sso-trial";
      domain = config.noosphere.domain;
      zone = "sso.${domain}";
      idp = "https://id.${domain}";

      # Pocket ID puts the group's name (not its id) in the `groups` claim.
      adminGroup = "Admin";
      # An empty Pocket ID group (_tofunix/pharos): no user is ever in it, so
      # a host restricted to it shows what each tool does with a logged-in user
      # who is not allowed.
      nobodyGroup = "SsoTrialNobody";

      o2pService = "oauth2-proxy";
      o2pAddress = "http://${o2pService}.${namespace}.svc.cluster.local";
      taAddress = "http://tinyauth.${namespace}.svc.cluster.local:3000";

      whoamiLabels.app = "whoami";
      tinyauthLabels.app = "tinyauth";

      # The Pocket ID client of each tool, written by tofunix
      # (_tofunix/patterns/clients.nix) into this namespace, as the env
      # variables the tool reads them from.
      oidcEnv = idVar: secretVar: secretName: [
        {
          name = idVar;
          valueFrom.secretKeyRef = {
            name = secretName;
            key = "client-id";
          };
        }
        {
          name = secretVar;
          valueFrom.secretKeyRef = {
            name = secretName;
            key = "client-secret";
          };
        }
      ];

      # The same small footprint for every trial pod. No limits (HOM-52).
      requests = {
        cpu = "5m";
        memory = "32Mi";
      };

      # One protected host or path, routed to whoami through a Middleware.
      protected =
        {
          host,
          middleware,
          path ? "/",
          # Only one Ingress per host may ask cert-manager for the certificate.
          issuer ? true,
        }:
        {
          inherit
            namespace
            host
            path
            issuer
            ;
          service = "whoami";
          port = 80;
          tlsSecret = "${builtins.head (lib.splitString "." host)}-tls";
          annotations."traefik.ingress.kubernetes.io/router.middlewares" =
            "${namespace}-${middleware}@kubernetescrd";
        };

      forwardAuth = address: authResponseHeaders: {
        metadata = { inherit namespace; };
        spec.forwardAuth = {
          inherit address authResponseHeaders;
          trustForwardHeader = true;
        };
      };
      o2pHeaders = [
        "X-Auth-Request-User"
        "X-Auth-Request-Email"
        "X-Auth-Request-Groups"
      ];
    in
    {
      applications.sso-trial = {
        inherit namespace;
        createNamespace = true;

        sopsSecrets = [ "sso-trial-oauth2-proxy-cookie" ];

        # --- The backend: echoes every request header (/ as text, /api as JSON).

        resources.deployments.whoami.spec = {
          replicas = 1;
          selector.matchLabels = whoamiLabels;
          template = {
            metadata.labels = whoamiLabels;
            spec.containers = [
              {
                name = "whoami";
                image = "traefik/whoami:v1.12.0";
                ports = [
                  {
                    name = "http";
                    containerPort = 80;
                  }
                ];
                resources.requests = {
                  cpu = "5m";
                  memory = "16Mi";
                };
              }
            ];
          };
        };

        resources.services.whoami.spec = {
          selector = whoamiLabels;
          ports = [
            {
              name = "http";
              port = 80;
              targetPort = "http";
            }
          ];
        };

        # --- oauth2-proxy, forward-auth mode: every request it is asked about
        # gets 202 (static upstream) once there is a session, and a redirect to
        # Pocket ID otherwise.

        helm.releases.${o2pService} = {
          chart = charts.oauth2-proxy.oauth2-proxy;
          values = {
            # No chart-made Secret: the credentials come from two Secrets the
            # chart cannot merge (tofunix's OIDC client, the clan var's cookie
            # secret), through extraEnv below.
            proxyVarsAsSecrets = false;

            config = {
              emailDomains = [ "*" ];
              # Forward auth: nothing is proxied, an authenticated request is
              # just answered 202.
              upstreams = [ "static://202" ];
            };

            extraArgs = {
              provider = "oidc";
              provider-display-name = "Pocket ID";
              oidc-issuer-url = idp;
              scope = "openid email profile groups";
              oidc-groups-claim = "groups";
              redirect-url = "https://oauth2-proxy.${zone}/oauth2/callback";

              reverse-proxy = "true";
              skip-provider-button = "true";

              cookie-name = "_sso_trial_o2p";
              cookie-domain = ".${zone}";
              # Where it may send the browser back to after login and logout:
              # the trial hosts, and Pocket ID's end-session endpoint.
              whitelist-domain = ".${zone},id.${domain}";
              cookie-secure = "true";
              cookie-samesite = "lax";
              cookie-expire = "12h";
              cookie-refresh = "1h";

              set-xauthrequest = "true";

              # The Garage requirement: never set or replace Authorization, and
              # never treat a client's Bearer as a login. All of these are the
              # defaults except pass-basic-auth; spelled out so a chart or
              # default change cannot flip them silently.
              set-authorization-header = "false";
              pass-authorization-header = "false";
              pass-access-token = "false";
              pass-basic-auth = "false";
              skip-jwt-bearer-tokens = "false";
            };

            extraEnv =
              oidcEnv "OAUTH2_PROXY_CLIENT_ID" "OAUTH2_PROXY_CLIENT_SECRET" "sso-trial-oauth2-proxy-oidc"
              ++ [
                {
                  name = "OAUTH2_PROXY_COOKIE_SECRET";
                  valueFrom.secretKeyRef = {
                    name = "sso-trial-oauth2-proxy-cookie";
                    key = "cookie-secret";
                  };
                }
              ];

            resources.requests = requests;
          };
        };

        # --- tinyauth: server-side sessions in SQLite. An emptyDir on purpose:
        # the trial shows what a restart does to them.

        resources.deployments.tinyauth.spec = {
          replicas = 1;
          selector.matchLabels = tinyauthLabels;
          template = {
            metadata.labels = tinyauthLabels;
            spec = {
              containers = [
                {
                  name = "tinyauth";
                  image = "ghcr.io/tinyauthapp/tinyauth:v5.2.0";
                  ports = [
                    {
                      name = "http";
                      containerPort = 3000;
                    }
                  ];
                  env =
                    let
                      provider = "TINYAUTH_OAUTH_PROVIDERS_POCKETID_";
                    in
                    lib.mapAttrsToList (name: value: { inherit name value; }) {
                      # Its cookie goes on the parent of this host: .sso.<domain>.
                      TINYAUTH_APPURL = "https://tinyauth.${zone}";
                      # The default is relative to the working directory.
                      TINYAUTH_DATABASE_PATH = "/data/tinyauth.db";
                      TINYAUTH_AUTH_SECURECOOKIE = "true";
                      # 12 h, the same as oauth2-proxy's cookie.
                      TINYAUTH_AUTH_SESSIONEXPIRY = "43200";
                      # Traefik's pods, which send the X-Forwarded-* headers.
                      TINYAUTH_AUTH_TRUSTEDPROXIES = "10.42.0.0/16";
                      # Straight to Pocket ID; remove to see tinyauth's own page.
                      TINYAUTH_OAUTH_AUTOREDIRECT = "pocketid";

                      "${provider}NAME" = "Pocket ID";
                      "${provider}AUTHURL" = "${idp}/authorize";
                      "${provider}TOKENURL" = "${idp}/api/oidc/token";
                      "${provider}USERINFOURL" = "${idp}/api/oidc/userinfo";
                      "${provider}REDIRECTURL" = "https://tinyauth.${zone}/api/oauth/callback/pocketid";
                      "${provider}SCOPES" = "openid email profile groups";

                      # Per-host access rules, matched on the full host.
                      TINYAUTH_APPS_WHOAMI_CONFIG_DOMAIN = "whoami-ta.${zone}";
                      TINYAUTH_APPS_WHOAMI_OAUTH_GROUPS = adminGroup;
                      TINYAUTH_APPS_DENIED_CONFIG_DOMAIN = "denied-ta.${zone}";
                      TINYAUTH_APPS_DENIED_OAUTH_GROUPS = nobodyGroup;
                    }
                    # No TINYAUTH_AUTH_USERS: OAuth is the only way in.
                    ++ oidcEnv "${provider}CLIENTID" "${provider}CLIENTSECRET" "sso-trial-tinyauth-oidc";
                  volumeMounts = [
                    {
                      name = "data";
                      mountPath = "/data";
                    }
                  ];
                  resources.requests = requests;
                }
              ];
              volumes = [
                {
                  name = "data";
                  emptyDir = { };
                }
              ];
            };
          };
        };

        resources.services.tinyauth.spec = {
          selector = tinyauthLabels;
          ports = [
            {
              name = "http";
              port = 3000;
              targetPort = "http";
            }
          ];
        };

        # --- Middlewares. Never `Authorization` in authResponseHeaders: Traefik
        # would replace the client's header with the auth server's.

        resources.middlewares = {
          o2p = forwardAuth "${o2pAddress}/" o2pHeaders;
          # Does forward-auth (proxy) mode honour allowed_groups at all? The
          # docs only describe it on /oauth2/auth. If this host lets you in,
          # it does not.
          o2p-denied-proxy = forwardAuth "${o2pAddress}/?allowed_groups=${nobodyGroup}" o2pHeaders;
          # The documented endpoint: answers 202 or 401 only, so a user with
          # no session gets a bare 401 here instead of a login redirect.
          o2p-denied-authonly = forwardAuth "${o2pAddress}/oauth2/auth?allowed_groups=${nobodyGroup}" o2pHeaders;
          ta = forwardAuth "${taAddress}/api/auth/traefik" [
            "Remote-User"
            "Remote-Email"
            "Remote-Groups"
            "Remote-Name"
          ];
        };

        # --- Hosts. Each tool's own host (OIDC callback, sign-out, tinyauth's
        # login page), then the protected ones, all in front of whoami.

        ingresses = {
          oauth2-proxy = {
            inherit namespace;
            host = "oauth2-proxy.${zone}";
            service = o2pService;
            port = 80;
            tlsSecret = "oauth2-proxy-tls";
          };
          tinyauth = {
            inherit namespace;
            host = "tinyauth.${zone}";
            service = "tinyauth";
            port = 3000;
            tlsSecret = "tinyauth-tls";
          };

          whoami-o2p = protected {
            host = "whoami-o2p.${zone}";
            middleware = "o2p";
          };
          denied-o2p = protected {
            host = "denied-o2p.${zone}";
            middleware = "o2p-denied-proxy";
          };
          denied-o2p-authonly = protected {
            host = "denied-o2p.${zone}";
            path = "/authonly";
            middleware = "o2p-denied-authonly";
            issuer = false;
          };
          whoami-ta = protected {
            host = "whoami-ta.${zone}";
            middleware = "ta";
          };
          # Denied by tinyauth's own per-host rule (TINYAUTH_APPS_DENIED_*).
          denied-ta = protected {
            host = "denied-ta.${zone}";
            middleware = "ta";
          };

          # The real SSO (apps/pharos/sso) through the ingress helper's
          # `sso` option, before real apps depend on it: Bearer pass-through,
          # identity headers, group refusal. Its cookie is the real one, on
          # .<domain>, which covers these hosts too.
          whoami-sso = {
            inherit namespace;
            host = "whoami-sso.${zone}";
            service = "whoami";
            port = 80;
            tlsSecret = "whoami-sso-tls";
            sso.groups = [ "admin" ];
          };
          whoami-sso-denied = {
            inherit namespace;
            host = "whoami-sso-denied.${zone}";
            service = "whoami";
            port = 80;
            tlsSecret = "whoami-sso-denied-tls";
            sso.groups = [ "sso_trial_nobody" ];
          };
        };
      };
    };
}
