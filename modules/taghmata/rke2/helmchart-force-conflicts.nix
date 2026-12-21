# Stopgap for an RKE2 1.37.3 bug (klipper-helm v0.14.0-build20261117,
# HOM-224): a bundled HelmChart with `takeOwnership: true` runs Helm with
# server-side apply off and `forceConflicts: true`, which Helm refuses
# ("forceConflicts enabled when serverSideApply disabled"). The install job
# still exits 0, so nothing looks broken, but it retries every few seconds and
# piles up failed release Secrets. It hits rke2-gateway-api-crd,
# rke2-multus-crd and rke2-runtimeclasses. Their objects exist and are fine.
#
# The fix by hand was to patch `spec.forceConflicts` to false and delete the
# failed release Secrets. rke2-server rewrites the HelmCharts from its
# manifests on every start, so every server deploy or reboot undid it. This
# timer re-applies it: it patches only one of these three charts whose value
# is still true, and deletes only that chart's own failed releases
# (`owner=helm,name=<chart>,status=failed`).
#
# Remove it once an RKE2 release fixes the bug: on each rke2_1_37 bump, stop
# the timer on one server, restart rke2-server there, and check that the
# three HelmCharts settle without it.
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
      charts = [
        "rke2-gateway-api-crd"
        "rke2-multus-crd"
        "rke2-runtimeclasses"
      ];
    in
    {
      config = lib.mkIf cfg.enable {
        systemd.services.rke2-helmchart-force-conflicts = {
          description = "Re-apply the RKE2 1.37 HelmChart forceConflicts stopgap";
          after = [ "rke2-server.service" ];
          requisite = [ "rke2-server.service" ];
          path = [ pkgs.kubectl ];
          environment.KUBECONFIG = "/etc/rancher/rke2/rke2.yaml";
          serviceConfig.Type = "oneshot";
          script = ''
            set -uo pipefail
            for chart in ${lib.escapeShellArgs charts}; do
              # Absent (not installed yet, or the API isn't up): nothing to do.
              force=$(kubectl -n kube-system --request-timeout=20s get helmchart "$chart" \
                -o jsonpath='{.spec.forceConflicts}' 2>/dev/null) || continue
              if [ "$force" = true ]; then
                kubectl -n kube-system --request-timeout=20s patch helmchart "$chart" \
                  --type merge -p '{"spec":{"forceConflicts":false}}'
              fi
              kubectl -n kube-system --request-timeout=20s delete secret --ignore-not-found \
                -l "owner=helm,name=$chart,status=failed"
            done
          '';
        };

        # Soon after boot, then every 5 minutes: rke2-server rewrites the
        # charts on start, and the loop meanwhile only costs failed Secrets.
        systemd.timers.rke2-helmchart-force-conflicts = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "5min";
            OnUnitActiveSec = "5min";
            RandomizedDelaySec = "30s";
          };
        };
      };
    };
}
