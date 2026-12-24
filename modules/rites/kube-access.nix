# kubectl access to taghmata, declared (HOM-177): /etc/kube/omnissiah.yaml,
# on KUBECONFIG after ~/.kube/config. docs/manual.md "kubectl login through
# Pocket ID (HOM-177)".
#
# One cluster, `taghmata` (the API VIP, k8s.omnissiah.internal, with RKE2's
# public server CA from ./_kube-access), and up to two contexts:
#
#   default      the owner's Pocket ID login (oidc.enable): kubelogin's
#                get-token with the `kubernetes` client, the token cached in
#                the desktop keyring rather than in ~/.kube/cache. RBAC makes
#                `oidc:k8s-admins` cluster-admin (nixidy app kube-access).
#   taghmata-ro  the read-only ServiceAccount kube-access/agent-readonly
#                (readOnly.enable): its long-lived token is the shared clan
#                var kube-agent-token, read through `tokenFile`. No Secrets,
#                no writes, no exec. For agents.
#
# The file is the same everywhere it's enabled and holds no secret, so it can
# live in /etc and the store. ~/.kube/config comes first on KUBECONFIG, so
# kubectl writes (use-context, set-context) still land there, and an entry it
# defines under the same name wins: the old `default` context there (the RKE2
# admin certificate) hides this one until it is deleted from ~/.kube/config.
#
# Both a NixOS and a nix-darwin module (genetor has no clan vars here, so only
# the login).
{ ... }:
let
  module =
    { isDarwin }:
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (lib)
        mkEnableOption
        mkIf
        mkOption
        types
        ;
      cfg = config.services.imperium.kubeAccess;

      # From the shared values, not config.noosphere: genetor (darwin) has no
      # noosphere options.
      noosphere = import ../cartographa/_noosphere-values.nix;
      issuer = "https://${noosphere.sso.provider}.${noosphere.domain}";

      path = "/etc/kube/omnissiah.yaml";
      tokenFile = config.clan.core.vars.generators.kube-agent-token.files.token.path;

      kubeconfig = (pkgs.formats.yaml { }).generate "omnissiah-kubeconfig.yaml" {
        apiVersion = "v1";
        kind = "Config";
        preferences = { };
        clusters = [
          {
            name = "taghmata";
            cluster = {
              # cartographa's lan.domain, spelled out (modules/cartographa/_chart.nix).
              server = "https://k8s.omnissiah.internal:6443";
              certificate-authority = "${./_kube-access/taghmata-server-ca.crt}";
            };
          }
        ];
        users =
          lib.optional cfg.oidc.enable {
            name = "taghmata-oidc";
            user.exec = {
              apiVersion = "client.authentication.k8s.io/v1";
              command = lib.getExe' pkgs.kubelogin-oidc "kubectl-oidc_login";
              args = [
                "get-token"
                "--oidc-issuer-url=${issuer}"
                "--oidc-client-id=kubernetes"
                "--oidc-extra-scope=groups"
                "--oidc-extra-scope=profile"
                "--oidc-extra-scope=email"
                # Secret Service (gnome-keyring) on the workstations, the
                # Keychain on genetor.
                "--token-cache-storage=keyring"
              ];
              # The browser opens from the terminal; without one (an agent's
              # pipe), get-token still answers from the cache or fails.
              interactiveMode = "IfAvailable";
              provideClusterInfo = false;
            };
          }
          ++ lib.optional cfg.readOnly.enable {
            name = "taghmata-ro";
            user.tokenFile = tokenFile;
          };
        contexts =
          lib.optional cfg.oidc.enable {
            name = "default";
            context = {
              cluster = "taghmata";
              user = "taghmata-oidc";
            };
          }
          ++ lib.optional cfg.readOnly.enable {
            name = "taghmata-ro";
            context = {
              cluster = "taghmata";
              user = "taghmata-ro";
            };
          };
        # Used only when ~/.kube/config sets none: read-only if there is
        # read-only, so a bare `kubectl` never starts as cluster-admin.
        current-context = if cfg.readOnly.enable then "taghmata-ro" else "default";
      };
    in
    {
      options.services.imperium.kubeAccess = {
        enable = mkEnableOption "the declared taghmata kubeconfig (/etc/kube/omnissiah.yaml)";
        oidc.enable = mkOption {
          type = types.bool;
          default = true;
          description = "Context `default`: the owner's Pocket ID login through kubelogin.";
        };
        readOnly = {
          enable = mkOption {
            type = types.bool;
            default = false;
            description = "Context `taghmata-ro`: the agents' read-only ServiceAccount token (clan var kube-agent-token).";
          };
          owner = mkOption {
            type = types.str;
            default = "apetrovic";
            description = "Who may read the token file: the user kubectl runs as.";
          };
          group = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "A group that may read the token file too (mode 0440), for a second agent user.";
          };
        };
        homeLinks = mkOption {
          type = types.attrsOf types.str;
          default = { };
          example.hermes = "/var/lib/hermes";
          description = ''
            User to home directory: link ~/.kube/config to the declared file,
            for users whose processes never read KUBECONFIG (services, plain
            ssh commands). An existing ~/.kube/config is left alone.
          '';
        };
      };

      config = mkIf cfg.enable (
        lib.mkMerge [
          {
            assertions = [
              {
                assertion = cfg.oidc.enable || cfg.readOnly.enable;
                message = "services.imperium.kubeAccess: enable oidc, readOnly or both.";
              }
              {
                assertion = !(isDarwin && cfg.readOnly.enable);
                message = "services.imperium.kubeAccess.readOnly needs clan vars, which this darwin module doesn't wire.";
              }
            ];

            environment.etc."kube/omnissiah.yaml".source = kubeconfig;
            environment.variables.KUBECONFIG = "$HOME/.kube/config:${path}";
            environment.systemPackages = [
              pkgs.kubectl
            ]
            ++ lib.optional cfg.oidc.enable pkgs.kubelogin-oidc;
          }

          (lib.optionalAttrs (!isDarwin) {
            systemd.tmpfiles.rules = lib.concatLists (
              lib.mapAttrsToList (user: home: [
                "d ${home}/.kube 0700 ${user} ${config.users.users.${user}.group} -"
                "L ${home}/.kube/config - - - - ${path}"
              ]) cfg.homeLinks
            );

            # The read-only ServiceAccount's token, pasted once for every
            # machine that enables readOnly (shared). Piped, not typed: the
            # hidden prompt mangles long tokens.
            #
            #   kubectl --context default -n kube-access get secret agent-readonly-token \
            #     -o jsonpath='{.data.token}' | base64 -d | clan vars set <machine> kube-agent-token/token
            #
            # Revoke it by deleting that Secret (the controller mints a new
            # token), then set the var again and deploy.
            clan.core.vars.generators.kube-agent-token = mkIf cfg.readOnly.enable {
              share = true;

              prompts.token = {
                description = "The kube-access/agent-readonly ServiceAccount token (pipe it in; see modules/rites/kube-access.nix)";
                type = "hidden";
                persist = true;
              };

              files.token = {
                secret = true;
                inherit (cfg.readOnly) owner;
                mode = if cfg.readOnly.group == null then "0400" else "0440";
              }
              // lib.optionalAttrs (cfg.readOnly.group != null) { inherit (cfg.readOnly) group; };

              runtimeInputs = [ pkgs.coreutils ];

              script = ''
                set -euo pipefail

                token="$(tr -d '[:space:]' < "$prompts/token")"

                # A ServiceAccount token is a JWT: three base64url parts, the
                # header starting with eyJ ({"). Anything else is a mis-paste.
                case "$token" in
                  eyJ*.*.*) ;;
                  *)
                    echo "kube-agent-token: expected a JWT (eyJ….….…)" >&2
                    exit 1
                    ;;
                esac

                printf '%s' "$token" > "$out/token"
              '';
            };
          })
        ]
      );
    };
in
{
  flake.nixosModules.kube-access = module { isDarwin = false; };
  flake.darwinModules.kube-access = module { isDarwin = true; };
}
