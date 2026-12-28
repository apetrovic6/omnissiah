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
      pve2Pool = import ../../_pve2-pool.nix;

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

        helm.releases = {
          kube-state-metrics = subchart "kube-state-metrics" {
            fullnameOverride = "kube-state-metrics";
            releaseLabel = true;
            prometheusScrape = false;
            inherit (pve2Pool) tolerations affinity;
            priorityClassName = "best-effort-apps";
            # HOM-142: collect only the resource families actually consumed by
            # VMRules/recording rules, Grafana dashboards and Glance. The chart
            # default enables 28 collectors; the other 14 (certificatesigningrequests,
            # configmaps, endpointslices, ingresses, leases, limitranges,
            # mutatingwebhookconfigurations, networkpolicies, replicationcontrollers,
            # secrets, services, storageclasses, validatingwebhookconfigurations,
            # volumeattachments) emit series nothing queries. RBAC follows this list.
            # kube_state_metrics_* self-metrics are unaffected (not a collector).
            collectors = [
              "cronjobs"
              "daemonsets"
              "deployments"
              "horizontalpodautoscalers"
              "jobs"
              "namespaces"
              "nodes"
              "persistentvolumeclaims"
              "persistentvolumes"
              "poddisruptionbudgets"
              "pods"
              "replicasets"
              "resourcequotas"
              "statefulsets"
            ];
            # 2026-12-10..28 (HOM-141): memory p99 188 Mi / max 252 Mi, CPU p90 0.013 cores.
            # Request keeps it out of BestEffort; no CPU limit.
            resources.requests = {
              cpu = "15m";
              memory = "208Mi";
            };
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
            # HOM-77 PR 3a: platform (Never); subchart 6.0.1 priorityClassName
            # reaches the DaemonSet, which rolls one node at a time.
            priorityClassName = "platform";
            image.distroless = true;
            # Read host textfile metrics (the borg jobs, HOM-24/163): the chart
            # already mounts the host root at /host/root, and every RKE2 node
            # creates /var/lib/node-exporter-textfile (modules/stc/_taghmata.nix `common`).
            extraArgs = [
              "--collector.textfile.directory=/host/root/var/lib/node-exporter-textfile"
            ];
            # 7-day usage (per-node DaemonSet, max across nodes): memory p95
            # 30.2 Mi / max 32.5 Mi, CPU p90 0.0089 cores. Request keeps the
            # daemonset out of BestEffort; no CPU limit.
            resources.requests = {
              cpu = "10m";
              memory = "48Mi";
            };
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
