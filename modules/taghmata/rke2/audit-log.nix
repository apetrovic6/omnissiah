# The apiserver's audit log (HOM-79), docs/manual.md "Cluster audit log (HOM-79)".
#
# It goes to the apiserver's stdout (`-`), so nothing else is needed: kubelet
# rotates the container log and the VLAgent ships it to VictoriaLogs like any
# pod's. rke2's own default, a file under server/logs, would need its own
# shipping.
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
      # JSON is YAML.
      policy = pkgs.writeText "rke2-audit-policy.yaml" (builtins.toJSON (import ./_audit-policy.nix));
      # Mounted into the static pod by rke2, as in ./oidc-authn.nix: no extra mount.
      configPath = "/etc/rancher/rke2/audit-policy.yaml";
    in
    {
      config = lib.mkIf cfg.enable {
        environment.etc."rancher/rke2/audit-policy.yaml" = {
          mode = "0644";
          source = policy;
        };
        services.rke2.extraFlags = [
          "--kube-apiserver-arg=audit-policy-file=${configPath}"
          "--kube-apiserver-arg=audit-log-path=-"
        ];
        # The path is constant, so a changed policy needs this to take effect.
        # One fabricator at a time.
        systemd.services.rke2-server.restartTriggers = [ policy ];
      };
    };
}
