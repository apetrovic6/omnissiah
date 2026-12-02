# Scrapes that feed the Glance Homelab page (apps/augur/glances/_config/homelab.nix):
# certificate expiry (cert-manager), ArgoCD app state, Longhorn volume health
# and disk use. Each keeps only the series a card reads, so the head grows by a
# few hundred series rather than the thousands these endpoints export
# (measured 2026-12-02: cert-manager 466, the ArgoCD controller 1,035, Longhorn
# about 12 per volume plus 2 per Backup CR, 707 of them).
#
# Longhorn's per-volume "last backup" comes from kube-state-metrics instead
# (customResourceState on BackupVolume, in ./default.nix): Longhorn only
# exports per-backup series.
#
# The observability Prometheus selects monitors labelled
# {release: kube-prometheus-stack}, in every namespace.
{ ... }: {
  nixidy.envs.prod.apps.prometheus-dashboard-sources =
    { ... }:
    let
      namespace = "observability";

      # metricRelabelings that drop every series except the named metrics.
      keep = names: [
        {
          sourceLabels = [ "__name__" ];
          regex = builtins.concatStringsSep "|" names;
          action = "keep";
        }
      ];
    in
    {
      applications.prometheus-grafana.resources = {
        # The cert-manager controller's Service (cert-manager app); the
        # cainjector and webhook Services carry other component labels.
        serviceMonitors.cert-manager = {
          metadata = {
            inherit namespace;
            labels.release = "kube-prometheus-stack";
          };
          spec = {
            namespaceSelector.matchNames = [ "cert-manager" ];
            selector.matchLabels = {
              "app.kubernetes.io/name" = "cert-manager";
              "app.kubernetes.io/component" = "controller";
            };
            endpoints = [
              {
                port = "http-metrics";
                interval = "5m";
                # Keep the Certificate's own `namespace` label (the target's would
                # be cert-manager for every series).
                honorLabels = true;
                metricRelabelings = keep [
                  "certmanager_certificate_expiration_timestamp_seconds"
                  "certmanager_certificate_ready_status"
                ];
              }
            ];
          };
        };

        # ArgoCD is installed by RKE2 (autoDeployCharts in stc/taghmata.nix),
        # so enabling the chart's own ServiceMonitor would be a node deploy.
        # The application controller already exposes its `metrics` port; this
        # PodMonitor reads it from here instead. `argocd_app_info` carries each
        # app's sync_status and health_status.
        podMonitors.argocd-application-controller = {
          metadata = {
            inherit namespace;
            labels.release = "kube-prometheus-stack";
          };
          spec = {
            namespaceSelector.matchNames = [ "argocd" ];
            selector.matchLabels."app.kubernetes.io/name" = "argocd-application-controller";
            podMetricsEndpoints = [
              {
                port = "metrics";
                interval = "1m";
                metricRelabelings = keep [ "argocd_app_info" ];
              }
            ];
          };
        };

        # longhorn-backend selects every longhorn-manager pod, one per node;
        # each reports its own node's volumes and disks. The endpoint is slow
        # (it timed out through the apiserver proxy), hence the long timeout.
        serviceMonitors.longhorn = {
          metadata = {
            inherit namespace;
            labels.release = "kube-prometheus-stack";
          };
          spec = {
            namespaceSelector.matchNames = [ "longhorn-system" ];
            selector.matchLabels.app = "longhorn-manager";
            endpoints = [
              {
                port = "manager";
                interval = "2m";
                scrapeTimeout = "60s";
                metricRelabelings = keep [
                  "longhorn_volume_robustness"
                  "longhorn_node_storage_usage_bytes"
                  "longhorn_node_storage_capacity_bytes"
                ];
              }
            ];
          };
        };
      };
    };
}
