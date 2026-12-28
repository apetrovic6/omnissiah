{
  lib,
  vars,
  traefikPeer,
  vlURL,
  vmVersion,
}:
let
  shipping = import ../../../../../cartographa/_journal-shipping.nix;
  inherit (shipping) namespace;
  name = "victoria-logs-journal";
  service = "vmauth-${name}";
  port = 8427;
  tlsSecret = "logs-ingest-tls";
  labels."app.kubernetes.io/part-of" = name;
  podSelector.matchLabels = {
    "app.kubernetes.io/name" = "vmauth";
    "app.kubernetes.io/instance" = name;
  };
  ciphertexts = map (
    machine: vars.machine machine shipping.generator shipping.clusterFile
  ) shipping.machines;
in
{
  inherit podSelector;
  module = {
    # The owner provisions these separately. VMUsers have mandatory Secret refs;
    # missing ciphertext never enables an unauthenticated route.
    yamls = map builtins.readFile (builtins.filter builtins.pathExists ciphertexts) ++ [
      (builtins.toJSON {
        apiVersion = "traefik.io/v1alpha1";
        kind = "IngressRoute";
        metadata = {
          inherit namespace;
          name = "logs-ingest-deny-non-post";
          annotations."kubernetes.io/ingress.class" = "traefik";
        };
        # Ingress has no method matcher; reject other methods before its exact path rule.
        spec = {
          entryPoints = [ "websecure" ];
          tls.secretName = tlsSecret;
          routes = [
            {
              kind = "Rule";
              match = "Host(`${shipping.host}`) && !Method(`POST`)";
              priority = 100;
              services = [
                {
                  kind = "TraefikService";
                  name = "noop@internal";
                }
              ];
            }
          ];
        };
      })
    ];

    ingresses.logs-ingest = {
      inherit
        namespace
        service
        port
        tlsSecret
        ;
      inherit (shipping) host;
      auth.native = "vmauth checks each shipping machine's own VMUser credentials, and only POST reaches it";
      annotations."traefik.ingress.kubernetes.io/router.priority" = "10";
      paths = map (path: {
        inherit path;
        pathType = "Exact";
      }) shipping.ingestPaths;
    };

    resources = {
      vmAuths.${name} = {
        metadata = { inherit namespace labels; };
        spec = {
          # HOM-77 PR 3a: platform (Never); operator copies it to the pod.
          priorityClassName = "platform";
          port = toString port;
          internalListenPort = "8428";
          image.tag = vmVersion;
          disableSelfServiceScrape = true;
          podMetadata.labels = labels;
          userSelector.matchLabels = labels;
        };
      };

      vmUsers = lib.listToAttrs (
        map (machine: {
          name = shipping.secretName machine;
          value = {
            metadata = { inherit namespace labels; };
            spec = {
              username = machine;
              passwordRef = {
                name = shipping.secretName machine;
                key = "password";
              };
              disable_secret_creation = true;
              targetRefs = [
                {
                  static.url = vlURL;
                  paths = shipping.ingestPaths;
                  headers = [ "Authorization:" ];
                }
              ];
            };
          };
        }) shipping.machines
      );

      networkPolicies.${service} = {
        metadata = { inherit namespace labels; };
        spec = {
          inherit podSelector;
          policyTypes = [ "Ingress" ];
          ingress = [
            {
              from = [ traefikPeer ];
              ports = [
                {
                  inherit port;
                  protocol = "TCP";
                }
              ];
            }
          ];
        };
      };
    };
  };
}
