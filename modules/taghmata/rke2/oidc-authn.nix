# kubectl login through Pocket ID (HOM-177): a structured
# AuthenticationConfiguration that adds one JWT authenticator, for tokens the
# `kubernetes` client (tofunix pharos/clients.nix) gets from Pocket ID.
# docs/manual.md "kubectl login through Pocket ID (HOM-177)".
#
# - Users become `oidc:<preferred_username>` and groups `oidc:<group name>`;
#   the prefix keeps a Pocket ID name from ever matching a `system:` user or
#   group. RBAC is the nixidy app kube-access (`oidc:k8s-admins` is
#   cluster-admin).
# - Client certificates and ServiceAccount tokens are untouched: the
#   apiserver tries each authenticator in turn, and starts while Pocket ID is
#   down (it retries discovery in the background). The admin kubeconfig on
#   every fabricator keeps working whatever happens to Pocket ID.
# - The issuer's CA is the whole pkgs.cacert bundle, embedded. The apiserver
#   pod mounts the host's /etc/ssl/certs, whose NixOS files are symlinks to
#   /etc/static that don't exist inside the pod, so the system store is empty
#   there; pinning one Let's Encrypt root would break at its next chain change.
# - No `anonymous:` block: rke2 passes --anonymous-auth=false, and having both
#   is an error.
{ ... }: {
  flake.nixosModules.taghmata =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.imperium.taghmata.rke2.server;

      # rke2's podtemplate.ReadFiles mounts any --flag=/abs/path file argument
      # into the static pod at the same path. Do NOT add a
      # --kube-apiserver-extra-mount for it too: a duplicate mountPath makes
      # kubelet reject the pod (scheduler-scoring.nix, mars 2026-12-13). The
      # file alone is mounted, not its directory, so the apiserver never sees
      # a change without a restart.
      configPath = "/etc/rancher/rke2/authentication-config.yaml";

      issuer = "https://${config.noosphere.sso.url}";

      # JSON is YAML. jq reads the bundle at build time; builtins.readFile
      # would make evaluation build cacert first.
      authnConfig =
        pkgs.runCommand "rke2-authentication-config.yaml"
          {
            nativeBuildInputs = [ pkgs.jq ];
            inherit issuer;
            bundle = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          }
          ''
            jq -n --arg issuer "$issuer" --rawfile ca "$bundle" '{
              apiVersion: "apiserver.config.k8s.io/v1",
              kind: "AuthenticationConfiguration",
              jwt: [{
                issuer: {
                  url: $issuer,
                  audiences: ["kubernetes"],
                  certificateAuthority: $ca
                },
                claimMappings: {
                  username: { claim: "preferred_username", prefix: "oidc:" },
                  groups: { claim: "groups", prefix: "oidc:" }
                }
              }]
            }' > $out
          '';
    in
    {
      config = lib.mkIf cfg.enable {
        environment.etc."rancher/rke2/authentication-config.yaml" = {
          mode = "0644";
          source = authnConfig;
        };

        services.rke2.extraFlags = [
          "--kube-apiserver-arg=authentication-config=${configPath}"
        ];

        # The flag names a constant path, so a content-only change would not
        # rewrite the unit. Restart rke2-server when the file changes, one
        # fabricator at a time with etcd 3/3 between (manual section above).
        systemd.services.rke2-server.restartTriggers = [ authnConfig ];
      };
    };
}
