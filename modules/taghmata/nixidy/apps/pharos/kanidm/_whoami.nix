{
  charts,
  namespace,
  idmHost,
  whoamiHost,
}:
let
  pve2Pool = import ../../_pve2-pool.nix;
  proxy = "sso-kanidm";
  whoami = "whoami-kanidm";
  cookieSecret = "sso-kanidm-oauth2-proxy-cookie";
  oidcSecret = "sso-kanidm-kanidm-oauth2-credentials";
  whoamiLabels."app.kubernetes.io/name" = whoami;
  secretEnv = name: secret: key: {
    inherit name;
    valueFrom.secretKeyRef = {
      name = secret;
      inherit key;
    };
  };
in
{
  sopsSecrets = [ cookieSecret ];

  helm.releases.${proxy} = {
    chart = charts.oauth2-proxy.oauth2-proxy;
    values = {
      inherit (pve2Pool) tolerations affinity;
      priorityClassName = "best-effort-apps";
      fullnameOverride = proxy;
      resources.requests = {
        cpu = "10m";
        memory = "32Mi";
      };

      proxyVarsAsSecrets = false;
      extraEnv = [
        (secretEnv "OAUTH2_PROXY_CLIENT_ID" oidcSecret "client-id")
        (secretEnv "OAUTH2_PROXY_CLIENT_SECRET" oidcSecret "client-secret")
        (secretEnv "OAUTH2_PROXY_COOKIE_SECRET" cookieSecret "cookie-secret")
      ];

      config = {
        # The SPN fills the proxy's email slot; admission is by group alone.
        emailDomains = [ "*" ];
        upstreams = [ "http://${whoami}.${namespace}.svc.cluster.local/" ];
      };
      extraArgs = {
        provider = "oidc";
        provider-display-name = "Kanidm";
        oidc-issuer-url = "https://${idmHost}/oauth2/openid/${proxy}";
        oidc-email-claim = "preferred_username";
        oidc-groups-claim = "pilot_roles";
        scope = "openid profile";
        allowed-group = "admin";
        code-challenge-method = "S256";
        insecure-oidc-skip-nonce = "false";
        redirect-url = "https://${whoamiHost}/oauth2/callback";
        reverse-proxy = "true";
        skip-provider-button = "true";

        # No Domain attribute: the pilot cookie belongs only to this host.
        cookie-name = "__Host-sso-kanidm";
        cookie-path = "/";
        cookie-secure = "true";
        cookie-samesite = "lax";
        cookie-refresh = "1m";

        pass-basic-auth = "false";
        pass-user-headers = "false";
        pass-authorization-header = "false";
        request-logging = "false";
        pass-access-token = "false";
      };
    };
  };

  ingresses.${whoami} = {
    inherit namespace;
    host = whoamiHost;
    service = proxy;
    port = 80;
    tlsSecret = "${whoami}-tls";
    auth.native = "the backend is oauth2-proxy (sso-kanidm), logging in against Kanidm";
  };

  resources.deployments.${whoami}.spec = {
    selector.matchLabels = whoamiLabels;
    template = {
      metadata.labels = whoamiLabels;
      spec = {
        inherit (pve2Pool) tolerations affinity;
        priorityClassName = "best-effort-apps";
        automountServiceAccountToken = false;
        containers = [
          {
            name = whoami;
            # Serve a fixed success response, never reflect request headers or cookies.
            image = "docker.io/library/busybox:1.37.0";
            command = [
              "sh"
              "-ec"
              ''
                mkdir -p /tmp/whoami
                printf '%s\n' 'Kanidm whoami pilot' > /tmp/whoami/index.html
                exec httpd -f -p 8080 -h /tmp/whoami
              ''
            ];
            ports = [
              {
                name = "http";
                containerPort = 8080;
              }
            ];
            readinessProbe.httpGet = {
              path = "/";
              port = "http";
            };
            resources.requests = {
              cpu = "5m";
              memory = "4Mi";
            };
          }
        ];
      };
    };
  };

  resources.services.${whoami}.spec = {
    selector = whoamiLabels;
    ports = [
      {
        name = "http";
        port = 80;
        targetPort = "http";
      }
    ];
  };

  resources.networkPolicies.${whoami}.spec = {
    podSelector.matchLabels = whoamiLabels;
    policyTypes = [ "Ingress" ];
    ingress = [
      {
        # A pod selector without a namespace selector is local to this namespace.
        from = [
          {
            podSelector.matchLabels = {
              "app.kubernetes.io/name" = "oauth2-proxy";
              "app.kubernetes.io/instance" = proxy;
            };
          }
        ];
        ports = [
          {
            protocol = "TCP";
            port = 8080;
          }
        ];
      }
    ];
  };
}
