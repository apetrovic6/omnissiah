{ ... }: {
  nixidy.envs.prod.apps.kanidm =
    { charts, config, ... }:
    let
      namespace = "kanidm";
      idm = "idm";
      idmHost = "${idm}.${config.noosphere.domain}";
      whoamiHost = "whoami-idm.${config.noosphere.domain}";
      tlsSecret = "${idm}-tls";
      serverConfig = "${idm}-server-config";
      serverConfigDir = "/etc/kanidm/pilot";
      serverLabels."app.kubernetes.io/part-of" = "kanidm-pilot";
      # Kanidm reserves `admin` for its built-in system administrator account.
      # Keep the pilot role separate from system administrator privileges.
      adminGroup = "pilot_admins";
      operatorSelector.matchLabels = {
        "app.kubernetes.io/name" = "kaniop";
        "app.kubernetes.io/instance" = "kaniop";
      };
      initialWave = wave: { "argocd.argoproj.io/sync-wave" = wave; };
    in
    {
      applications.kanidm = {
        inherit namespace;
        createNamespace = true;
        imports = [
          (import ./_whoami.nix {
            inherit
              charts
              namespace
              idmHost
              whoamiHost
              ;
          })
        ];
        annotations = initialWave "0";
        # The root app orders Application creation, not readiness. Sync after
        # the kaniop Deployment is available; no existing Argo config changes.
        # Manual sync, in order (CRDs → operator → Kanidm). pruneLast keeps the rendered
        # syncPolicy non-empty: an empty `syncPolicy: {}` is dropped on apply and leaves the
        # parent `apps` app permanently OutOfSync.
        syncPolicy = {
          autoSync.enable = false;
          syncOptions.pruneLast = true;
        };

        ingresses.${idm} = {
          inherit namespace tlsSecret;
          host = idmHost;
          service = idm; # The Service kaniop creates for the Kanidm resource.
          port = "https";
          auth.native = "Kanidm is the identity provider: its own login";
          # `issuer` defaults to true: cert-manager's ingress-shim issues the
          # Certificate into `tlsSecret` from the Ingress host. The same secret
          # fronts Traefik's re-encrypt and is mounted into the Kanidm pod.
        };

        resources = {
          serversTransports.${idm} = {
            metadata.annotations."kubernetes.io/ingress.class" = "traefik";
            # The public ACME chain is verified by Traefik's system roots.
            spec.serverName = idmHost;
          };

          configMaps.${serverConfig} = {
            metadata.annotations = initialWave "-2";
            data."server.toml" = ''
              version = "2"
              http_client_address_info.x-forward-for = ["10.42.0.0/16"]

              [online_backup]
              schedule = "@daily"
              versions = 7
            '';
          };

          # Only Traefik and the operator can reach Kanidm's pod HTTPS port.
          # Other cluster pods cannot supply arbitrary X-Forwarded-For values.
          networkPolicies.${idm} = {
            metadata.annotations = initialWave "-2";
            spec = {
              podSelector.matchLabels = serverLabels;
              policyTypes = [ "Ingress" ];
              ingress = [
                {
                  from = [
                    {
                      # The operator runs in `default` (apps/pharos/kaniop).
                      namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "default";
                      podSelector = operatorSelector;
                    }
                    {
                      namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "kube-system";
                      podSelector.matchLabels."app.kubernetes.io/name" = "rke2-traefik";
                    }
                  ];
                  ports = [
                    {
                      protocol = "TCP";
                      port = 8443;
                    }
                  ];
                }
              ];
            };
          };

          kanidms.${idm} = {
            metadata.annotations = initialWave "-1";
            spec = {
              domain = idmHost;
              origin = "https://${idmHost}";
              image = "kanidm/server:1.12.3";
              portName = "https";
              tlsSecretName = tlsSecret;
              podLabels = serverLabels;
              replicaGroups = [
                {
                  name = "main";
                  replicas = 1;
                  # Do not tolerate the Lucius taint: the Longhorn CSI daemon
                  # is absent there, so this pod cannot mount its PVC there.
                  resources = {
                    requests = {
                      cpu = "10m";
                      memory = "96Mi";
                    };
                    limits.memory = "512Mi";
                  };
                }
              ];
              service.annotations = {
                "traefik.ingress.kubernetes.io/service.serversscheme" = "https";
                "traefik.ingress.kubernetes.io/service.serverstransport" = "${namespace}-${idm}@kubernetescrd";
              };
              storage.volumeClaimTemplate.spec = {
                storageClassName = "longhorn";
                accessModes = [ "ReadWriteOnce" ];
                resources.requests.storage = "1Gi";
              };
              env = [
                {
                  name = "KANIDM_CONFIG";
                  value = "${serverConfigDir}/server.toml";
                }
              ];
              volumes = [
                {
                  name = serverConfig;
                  configMap.name = serverConfig;
                }
              ];
              volumeMounts = [
                {
                  name = serverConfig;
                  mountPath = serverConfigDir;
                  readOnly = true;
                }
              ];
            };
          };

          kanidmPersonAccounts.manjo.spec = {
            kanidmRef.name = idm;
            personAttributes.displayname = "manjo";
            # No `mail`: the whoami oauth2-proxy keys identity on
            # `preferred_username`, and the brief forbids inventing personal
            # data. If a later slice needs a verified email (the existing SSO
            # proxy's strict check does), the owner must set `personAttributes.mail`.
            credentialBootstrapDelivery = "event";
          };

          kanidmGroups.admin.spec = {
            kanidmRef.name = idm;
            kanidmName = adminGroup;
            members = [ "manjo" ];
            accountPolicy.credentialTypeMinimum = "passkey";
          };

          kanidmOAuth2Clients.sso-kanidm.spec = {
            kanidmRef.name = idm;
            displayname = "Kanidm whoami pilot";
            origin = "https://${whoamiHost}";
            redirectUrl = [ "https://${whoamiHost}/oauth2/callback" ];
            public = false;
            disableConsentPrompt = true;
            scopeMap = [
              {
                group = adminGroup;
                scopes = [
                  "openid"
                  "profile"
                ];
              }
            ];
            claimMap = [
              {
                name = "pilot_roles";
                joinStrategy = "array";
                valuesMap = [
                  {
                    group = adminGroup;
                    values = [ "admin" ];
                  }
                ];
              }
            ];
            secretKeyAliases = {
              clientId = [ "client-id" ];
              clientSecret = [ "client-secret" ];
            };
          };
        };
      };
    };
}
