# Ingress helpers for the applications.
#
# `ingresses.<name>`, an option of every application, for the common case: one
# host, one path, served by Traefik with a certificate from cert-manager.
#
#   applications.excalidraw.ingresses.excalidraw-ip-root = {
#     inherit namespace;
#     host = "excalidraw.${domain}";
#     service = "excalidraw";
#     port = 80;
#     tlsSecret = "excalidraw-tls";
#     glance = {
#       name = "Excalidraw";
#       icon = "di:excalidraw";
#       description = "Draw diagrams";
#       category = "utils";
#     };
#   };
#
# It becomes `resources.ingresses.<name>`. Several paths on the one host go in
# `paths`; anything else it cannot express (several hosts) is still written as
# `resources.ingresses` directly.
#
# Every Ingress declares who may use it (HOM-76), with exactly one of the
# three below; none, or more than one, fails the render naming the Ingress.
# There is no default, so an app is never left open by omission.
#
#   sso.groups = [ "admin" ];       # Pocket ID single sign-on in front
#   auth.native = "<why>";          # the app does its own login
#   auth.public = "<why>";          # deliberately open to the LAN and VPN
#
# Pocket ID single sign-on in front of the app (oauth2-proxy, apps/pharos/sso;
# see its README): `sso.groups` lists the Pocket ID groups (keys of
# ../../_pocketid-groups.nix) allowed in. There is no default, so an Ingress is
# never opened to every Pocket ID user by accident.
#
#   applications.longhorn.ingresses.longhorn-ip-root = {
#     ...
#     sso.groups = [ "admin" ];
#   };
#
# adds a forwardAuth Middleware `sso-admin` in the Ingress's namespace and the
# Traefik router annotation that uses it. `auth.native` and `auth.public` add
# nothing to the manifests: the reason is for the reader, and the check.
#
# `ingressAnnotations`, a module argument, builds the same annotations for a
# chart that renders its own Ingress and only takes annotations as a value.
{ lib }:
let
  inherit (lib)
    mkOption
    types
    optionalAttrs
    mapAttrs'
    nameValuePair
    filterAttrs
    ;

  issuerName = "letsencrypt-cloudflare";

  # --- Single sign-on (oauth2-proxy in namespace `sso`, apps/pharos/sso).

  pocketIdGroups = import ../../_pocketid-groups.nix;

  # oauth2-proxy in forward-auth mode: every path answers 202 with a session
  # and redirects to Pocket ID without one. allowed_groups is checked against
  # the `groups` claim (group names; any one of them is enough), and a
  # logged-in user outside them gets 403.
  ssoAuthAddress = "http://oauth2-proxy.sso.svc.cluster.local/";

  # Identity handed to the app. Traefik replaces any client-sent header of
  # the same name. Never `Authorization`: Traefik would overwrite the client's
  # own (the Garage web admin sends its token there).
  ssoAuthResponseHeaders = [
    "X-Auth-Request-User"
    "X-Auth-Request-Email"
    "X-Auth-Request-Groups"
    "X-Auth-Request-Preferred-Username"
  ];

  # oauth2-proxy renews the session every hour and answers with a new cookie.
  # Traefik drops that cookie unless it is named here. The browser then keeps
  # sending the old one, and Pocket ID ends the login when an old refresh token
  # comes back more than a minute after its renewal. Exact names: a session
  # over 4 kB is split into _0, _1, ...
  ssoSessionCookies = [ "_noosphere_sso" ] ++ lib.genList (n: "_noosphere_sso_${toString n}") 5;

  # The group set in one order, duplicates dropped.
  ssoGroupSet = groups: lib.sort lib.lessThan (lib.unique groups);

  # The claim name goes into the query unescaped, so it must be plain: an
  # empty name would give `allowed_groups=`, which oauth2-proxy reads as no
  # restriction at all, and `,` `&` `#` would split or cut the list.
  ssoClaimName =
    group:
    let
      name = pocketIdGroups.${group}.name;
    in
    if builtins.match "[A-Za-z0-9_.-]+" name != null then
      name
    else
      throw "ingresses: Pocket ID group ${group} has name \"${name}\", which can't go into allowed_groups as is";

  # One Middleware per namespace and group set: sso-admin, sso-admin-users, ...
  # (keys may hold `_`, Kubernetes names may not).
  ssoMiddlewareName =
    groups: "sso-${lib.replaceStrings [ "_" ] [ "-" ] (lib.concatStringsSep "-" (ssoGroupSet groups))}";

  ssoMiddleware = groups: {
    forwardAuth = {
      address = "${ssoAuthAddress}?allowed_groups=${
        lib.concatMapStringsSep "," ssoClaimName (ssoGroupSet groups)
      }";
      # Off: the X-Forwarded-* oauth2-proxy uses (the host and path to come
      # back to) are Traefik's own, never the client's. Today Traefik strips
      # client values at the entrypoint anyway; this keeps it so if trusted
      # IPs are ever added there.
      trustForwardHeader = false;
      authResponseHeaders = ssoAuthResponseHeaders;
      addAuthCookiesToResponse = ssoSessionCookies;
    };
  };

  # The Glance dashboard discovers services from these annotations
  # (apps/augur/glances): `category` is the group, `id` and `parent` build the tree.
  glanceAnnotations =
    glance:
    mapAttrs' (
      key: value: nameValuePair (if key == "category" then "category" else "glance/${key}") value
    ) (filterAttrs (_: value: value != null) (removeAttrs glance [ "family" ]));

  ingressAnnotations =
    {
      # Request a certificate from cert-manager.
      issuer ? true,
      # Traefik entrypoints the router listens on; null leaves it to Traefik.
      entrypoints ? null,
      # Keep ArgoCD from pruning or deleting the Ingress.
      protect ? false,
      # name, icon, description, category, and optionally url, id, parent.
      glance ? null,
      extra ? { },
    }:
    optionalAttrs issuer { "cert-manager.io/cluster-issuer" = issuerName; }
    // optionalAttrs (entrypoints != null) {
      "traefik.ingress.kubernetes.io/router.entrypoints" = entrypoints;
    }
    // optionalAttrs protect { "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false"; }
    // optionalAttrs (glance != null) (glanceAnnotations glance)
    // extra;

  glanceType = types.nullOr (
    types.submodule {
      options = {
        name = mkOption { type = types.str; };
        icon = mkOption { type = types.str; };
        description = mkOption { type = types.str; };
        category = mkOption { type = types.str; };
        url = mkOption {
          type = types.nullOr types.str;
          default = null;
        };
        id = mkOption {
          type = types.nullOr types.str;
          default = null;
        };
        parent = mkOption {
          type = types.nullOr types.str;
          default = null;
        };
        family = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Puts the app on the family page too, with this line under its name (apps/augur/glances/family.nix). Not an annotation.";
        };
      };
    }
  );

  ingressType = types.submodule {
    options = {
      namespace = mkOption { type = types.str; };
      host = mkOption {
        type = types.str;
        description = "Host name the Ingress answers for and the certificate is issued to.";
      };
      path = mkOption {
        type = types.str;
        default = "/";
      };
      paths = mkOption {
        type = types.nullOr (
          types.listOf (
            types.submodule {
              options = {
                path = mkOption { type = types.str; };
                pathType = mkOption {
                  type = types.enum [
                    "Prefix"
                    "Exact"
                  ];
                  default = "Prefix";
                };
              };
            }
          )
        );
        default = null;
        description = "Several paths on the host, all to `service`. Replaces `path` when set.";
      };
      sso = mkOption {
        default = null;
        description = "Pocket ID single sign-on in front of the Ingress (oauth2-proxy).";
        type = types.nullOr (
          types.submodule {
            options.groups = mkOption {
              # Required, no default: "everyone with a Pocket ID account" has
              # to be written out as groups too.
              type = types.nonEmptyListOf (types.enum (builtins.attrNames pocketIdGroups));
              description = "Pocket ID groups (keys of _pocketid-groups.nix) allowed in; any one is enough.";
            };
          }
        );
      };
      # The other two auth modes; see the header. Each needs a reason.
      auth = mkOption {
        default = { };
        type = types.submodule {
          options = {
            native = mkOption {
              type = types.nullOr types.nonEmptyStr;
              default = null;
              description = "Why there is no SSO in front: the app does its own login (OIDC, accounts, keys).";
            };
            public = mkOption {
              type = types.nullOr types.nonEmptyStr;
              default = null;
              description = "Why it is deliberately open to everyone who reaches the LAN Traefik.";
            };
          };
        };
      };
      service = mkOption {
        type = types.str;
        description = "Service that receives the traffic.";
      };
      port = mkOption {
        type = types.either types.port types.str;
        description = "Port of the Service, by number or by name.";
      };
      tlsSecret = mkOption {
        type = types.str;
        description = "Secret cert-manager stores the certificate in.";
      };
      issuer = mkOption {
        type = types.bool;
        default = true;
      };
      entrypoints = mkOption {
        type = types.nullOr types.str;
        default = "websecure";
      };
      protect = mkOption {
        type = types.bool;
        default = false;
      };
      glance = mkOption {
        type = glanceType;
        default = null;
      };
      annotations = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = "Further annotations.";
      };
      # For a service on a clan machine outside the cluster (cerberus, ryza,
      # ...): also creates `service` as an ExternalName Service pointing at
      # <machine>.omnissiah.internal, which CoreDNS answers from cartographa
      # (apps/enginarium/rke2-config), and Traefik routes to it
      # (allowExternalNameServices). `port` is then the machine's port.
      #
      # Not an Endpoints/EndpointSlice: ArgoCD's default resource.exclusions
      # drop those, so they are silently never applied while the app shows
      # Synced, and Traefik answers "no available server".
      #
      # The machine still has to accept the port from the cluster nodes
      # (their IPs; pod traffic leaves masqueraded), as ryza does for Hermes.
      outside = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "ryza";
        description = "Clan machine (cartographa name) the traffic goes to, instead of a pod.";
      };
    };
  };

  # The auth modes an Ingress sets; exactly one is allowed.
  authModes =
    ingress:
    lib.optional (ingress.sso != null) "sso.groups"
    ++ lib.optional (ingress.auth.native != null) "auth.native"
    ++ lib.optional (ingress.auth.public != null) "auth.public";

  module = { config, ... }: {
    options.ingresses = mkOption {
      type = types.attrsOf ingressType;
      default = { };
      description = "Single-host Traefik ingresses of this application.";
    };

    config.assertions = lib.mapAttrsToList (
      ingressName: ingress:
      let
        modes = authModes ingress;
      in
      {
        assertion = lib.length modes == 1;
        message = "ingresses.${ingressName} must declare its auth with exactly one of sso.groups, auth.native or auth.public; it sets ${
          if modes == [ ] then "none" else lib.concatStringsSep " and " modes
        } (docs/manual.md \"Cluster applications\")";
      }
    ) config.ingresses;

    config.resources.ingresses = lib.mapAttrs (_: ingress: {
      metadata = {
        inherit (ingress) namespace;
        annotations = ingressAnnotations {
          inherit (ingress) issuer entrypoints protect;
          glance =
            if ingress.glance == null then
              null
            else
              ingress.glance
              // {
                url = if ingress.glance.url != null then ingress.glance.url else "https://${ingress.host}";
              };
          extra =
            ingress.annotations
            // optionalAttrs (ingress.sso != null) {
              # In front of any middlewares the Ingress already names.
              "traefik.ingress.kubernetes.io/router.middlewares" = lib.concatStringsSep "," (
                [ "${ingress.namespace}-${ssoMiddlewareName ingress.sso.groups}@kubernetescrd" ]
                ++ lib.optional (
                  ingress.annotations ? "traefik.ingress.kubernetes.io/router.middlewares"
                ) ingress.annotations."traefik.ingress.kubernetes.io/router.middlewares"
              );
            };
        };
      };

      spec = {
        ingressClassName = "traefik";

        tls = [
          {
            secretName = ingress.tlsSecret;
            hosts = [ ingress.host ];
          }
        ];

        rules = [
          {
            inherit (ingress) host;
            http.paths =
              map
                (p: {
                  inherit (p) path pathType;
                  backend.service = {
                    name = ingress.service;
                    port = if builtins.isInt ingress.port then { number = ingress.port; } else { name = ingress.port; };
                  };
                })
                (
                  if ingress.paths != null then
                    ingress.paths
                  else
                    [
                      {
                        inherit (ingress) path;
                        pathType = "Prefix";
                      }
                    ]
                );
          }
        ];
      };
    }) config.ingresses;

    # The SSO Middlewares, one per group set, in the namespace of the Ingresses
    # that use them (a Traefik router may only use a Middleware of its own
    # namespace here: allowCrossNamespace is off). Ingresses with the same
    # group set share one. The same set in two namespaces of one app would
    # need two objects of one name, which nixidy can't hold, so it is an error.
    config.resources.middlewares = lib.foldl' (
      acc: ingress:
      let
        name = ssoMiddlewareName ingress.sso.groups;
        spec = ssoMiddleware ingress.sso.groups;
      in
      if acc ? ${name} && acc.${name}.metadata.namespace != ingress.namespace then
        throw "ingresses: SSO Middleware ${name} is needed in both ${acc.${name}.metadata.namespace} and ${ingress.namespace}; give them different group sets or apps"
      # Two different group sets can map to one name ([ "a_b" ] and
      # [ "a" "b" ]); the second would silently get the first's groups.
      else if acc ? ${name} && acc.${name}.spec != spec then
        throw "ingresses: two different SSO group sets map to Middleware ${name}; rename a group key"
      else
        acc
        // {
          ${name} = {
            metadata = { inherit (ingress) namespace; };
            inherit spec;
          };
        }
    ) { } (builtins.filter (ingress: ingress.sso != null) (builtins.attrValues config.ingresses));

    config.resources.services = lib.mapAttrs' (
      _: ingress:
      nameValuePair ingress.service {
        metadata = { inherit (ingress) namespace; };
        spec = {
          type = "ExternalName";
          externalName = "${ingress.outside}.omnissiah.internal";
          ports = [
            {
              name = "http";
              port = ingress.port;
              targetPort = ingress.port;
              protocol = "TCP";
            }
          ];
        };
      }
    ) (filterAttrs (_: ingress: ingress.outside != null) config.ingresses);
  };
in
{
  inherit module ingressAnnotations;
}
