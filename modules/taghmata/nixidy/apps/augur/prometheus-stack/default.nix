# What is left of kube-prometheus-stack after PR #310 retired its workloads and
# (2026-12-11) Grafana moved to its own app `grafana` (apps/augur/grafana):
# kube-state-metrics and node-exporter, still extracted as subcharts of the pinned
# kube-prometheus-stack 94.6.0 chart under the same Helm release identity.
#
# nixhelm has no standalone kube-state-metrics / prometheus-node-exporter chart,
# so they stay subcharts for now; moving them to vendored standalone charts is a
# possible follow-up, not part of the Grafana split.
{ ... }: {
  nixidy.envs.prod.apps.prometheus-stack =
    {
      charts,
      lib,
      vars,
      ...
    }:
    let
      namespace = "observability";

      kps = charts.prometheus-community.kube-prometheus-stack;
      releaseName = "kube-prometheus-stack";
      ntfySecretYaml = vars.shared "ntfy-access" "alertmanager-ntfy";

      subchart = chart: values: {
        name = releaseName;
        chart = "${kps}/charts/${chart}";
        includeCRDs = false;
        inherit values;
      };
    in
    {
      applications.prometheus-grafana = {
        inherit namespace;
        createNamespace = true;

        # HANDOVER GUARD (grafana split, 2026-12-11): the grafana objects this app
        # used to render are adopted by the new `grafana` app via tracking-id. Until
        # that adoption is verified live, automated pruning must be off, or this
        # app's first sync after the merge could delete them before the new app
        # applies them. Restore `prune = true` in a follow-up once every grafana
        # object carries tracking-id `grafana:` (see the handover runbook).
        syncPolicy.autoSync.prune = false;

        helm.releases = {
          kube-state-metrics = subchart "kube-state-metrics" {
            fullnameOverride = "kube-state-metrics";
            releaseLabel = true;
            prometheusScrape = false;
            # Glance uses the last backup timestamp from Longhorn BackupVolume.
            customResourceState = {
              enabled = true;
              config = {
                kind = "CustomResourceStateMetrics";
                spec.resources = [
                  {
                    groupVersionKind = {
                      group = "longhorn.io";
                      version = "v1beta2";
                      kind = "BackupVolume";
                    };
                    metricNamePrefix = "longhorn_backupvolume";
                    labelsFromPath.volume = [
                      "spec"
                      "volumeName"
                    ];
                    metrics = [
                      {
                        name = "last_backup_timestamp_seconds";
                        help = "When the newest backup of the volume was taken.";
                        each = {
                          type = "Gauge";
                          gauge.path = [
                            "status"
                            "lastBackupAt"
                          ];
                        };
                      }
                    ];
                  }
                ];
              };
            };
            rbac.extraRules = [
              {
                apiGroups = [ "longhorn.io" ];
                resources = [ "backupvolumes" ];
                verbs = [
                  "list"
                  "watch"
                ];
              }
            ];
          };

          prometheus-node-exporter = subchart "prometheus-node-exporter" {
            releaseLabel = true;
            prometheusScrape = false;
            image.distroless = true;
            podLabels.jobLabel = "node-exporter";
            service = {
              portName = "http-metrics";
              labels.jobLabel = "node-exporter";
            };
          };
        };

        # Preserve the Alertmanager ntfy SopsSecret's Argo owner. Pruning and
        # recreating it under another app could interrupt VM notifications.
        yamls = lib.optional (builtins.pathExists ntfySecretYaml) (builtins.readFile ntfySecretYaml);
      };
    };
}
