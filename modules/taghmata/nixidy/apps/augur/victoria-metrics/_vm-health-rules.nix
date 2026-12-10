# Native VictoriaMetrics stack health, prober liveness, backup freshness, and
# lucius data-disk alerts (replacing prometheus-prometheus,
# prometheus-prometheus-operator, and prometheus-config-reloaders).
{
  namespace,
  partOfLabels,
}:
let
  meta = {
    inherit namespace;
    labels = partOfLabels;
  };
  phoneWarn = {
    severity = "warning";
    notify = "phone";
  };
in
{
  vm-victoria-metrics-health = {
    metadata = meta;
    spec.groups = [
      {
        name = "victoria-metrics.prober";
        rules = [
          {
            alert = "VictoriaMetricsProberDown";
            expr = ''up{job="victoria-metrics-prober",namespace="${namespace}"} == 0'';
            "for" = "3m";
            labels.severity = "critical";
            annotations = {
              summary = "victoria-metrics-prober is not answering its metrics scrape";
              description = "The independent alerting watchdog and lucius/VM prober has been down for 3 minutes. While it is down, Watchdog heartbeats and LuciusNotReady/VictoriaMetricsUnavailable alerts stop.";
            };
          }
          {
            alert = "VictoriaMetricsProberAbsent";
            expr = ''absent(up{job="victoria-metrics-prober",namespace="${namespace}"})'';
            "for" = "3m";
            labels.severity = "critical";
            annotations = {
              summary = "victoria-metrics-prober is not being scraped";
              description = "No scrape series exists for job=victoria-metrics-prober in ${namespace} for 3 minutes. Check the Deployment, Service, and VMServiceScrape.";
            };
          }
          {
            alert = "VictoriaMetricsProberHeartbeatFailing";
            expr = ''increase(victoria_metrics_prober_heartbeat_failures_total{job="victoria-metrics-prober"}[5m]) > 0'';
            "for" = "2m";
            labels.severity = "critical";
            annotations = {
              summary = "victoria-metrics-prober is failing to post Watchdog to VMAlertmanager";
              description = "The prober's 30s Watchdog POST to VMAlertmanager failed {{ $value }} times in the last 5 minutes. Hosted Healthchecks will page after 5 minutes of silence.";
            };
          }
        ];
      }
      {
        name = "victoria-metrics.storage";
        rules = [
          {
            alert = "VMSingleReadOnlyMode";
            expr = ''vm_storage_is_read_only{job="vmsingle-victoria-metrics",namespace="${namespace}"} == 1'';
            "for" = "1m";
            labels.severity = "critical";
            annotations = {
              summary = "VMSingle switched into read-only mode";
              description = "VMSingle stopped accepting writes because free space on /mnt/victoria-metrics dropped below -storage.minFreeDiskSpaceBytes (5 GiB) or the filesystem remounted read-only.";
            };
          }
          {
            # Summed over `type`: per-protocol series (vmimport, influx, graphite, …)
            # are always 0 for unused protocols and paged 15 false criticals (2026-12-10).
            alert = "VMSingleNotIngestingSamples";
            expr = ''sum(rate(vm_rows_inserted_total{job="vmsingle-victoria-metrics",namespace="${namespace}"}[5m])) == 0'';
            "for" = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "VMSingle has ingested zero rows for 5 minutes";
              description = "vm_rows_inserted_total on vmsingle-victoria-metrics has not increased for 5 minutes. Check VMAgent remoteWrite errors, NetworkPolicy, and VMSingle disk space.";
            };
          }
          {
            alert = "VMSingleLowFreeDiskSpace";
            expr = ''vm_free_disk_space_bytes{job="vmsingle-victoria-metrics",namespace="${namespace}"} < 8 * 1024 * 1024 * 1024'';
            "for" = "15m";
            labels = phoneWarn;
            annotations = {
              summary = "VMSingle has less than 8 GiB free on its data disk";
              description = "VMSingle reports {{ $value | humanize1024 }}B free on /victoria-metrics-data. It enters read-only mode at 5 GiB free.";
            };
          }
          {
            alert = "LuciusDataDiskHighUsage";
            expr = ''
              1 - (
                node_filesystem_avail_bytes{job="node-exporter",mountpoint=~"/mnt/victoria-(metrics|logs)"}
                /
                node_filesystem_size_bytes{job="node-exporter",mountpoint=~"/mnt/victoria-(metrics|logs)"}
              ) > 0.80
            '';
            "for" = "15m";
            labels = phoneWarn;
            annotations = {
              summary = "lucius data disk {{ $labels.mountpoint }} is over 80% full";
              description = "{{ $labels.mountpoint }} on lucius has been above 80% used for 15 minutes ({{ $value | humanizePercentage }}). Size up the disk in manufactorum.nix rather than shortening retention.";
            };
          }
          {
            alert = "LuciusDataDiskAlmostFull";
            expr = ''
              1 - (
                node_filesystem_avail_bytes{job="node-exporter",mountpoint=~"/mnt/victoria-(metrics|logs)"}
                /
                node_filesystem_size_bytes{job="node-exporter",mountpoint=~"/mnt/victoria-(metrics|logs)"}
              ) > 0.90
            '';
            "for" = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "lucius data disk {{ $labels.mountpoint }} is over 90% full";
              description = "{{ $labels.mountpoint }} on lucius has been above 90% used for 5 minutes ({{ $value | humanizePercentage }}).";
            };
          }
          {
            alert = "LuciusDataDiskReadOnly";
            expr = ''node_filesystem_readonly{job="node-exporter",mountpoint=~"/mnt/victoria-(metrics|logs)"} == 1'';
            "for" = "1m";
            labels.severity = "critical";
            annotations = {
              summary = "lucius data disk {{ $labels.mountpoint }} is read-only";
              description = "node_filesystem_readonly reported 1 on {{ $labels.mountpoint }} (ext4 errors=remount-ro triggered).";
            };
          }
        ];
      }
      {
        name = "victoria-metrics.agent";
        rules = [
          {
            alert = "VMAgentConfigReloadFailed";
            expr = ''max_over_time(vm_promscrape_config_reload_successful{job="vmagent-victoria-metrics",namespace="${namespace}"}[5m]) == 0'';
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "VMAgent failed to reload its scrape configuration";
              description = "vm_promscrape_config_reload_successful has been 0 for 10 minutes on vmagent-victoria-metrics.";
            };
          }
          {
            alert = "VMAgentRemoteWriteErrors";
            expr = ''rate(vmagent_remotewrite_retries_count_total{job="vmagent-victoria-metrics",namespace="${namespace}"}[5m]) > 0'';
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "VMAgent is retrying remoteWrite pushes to VMSingle";
              description = "vmagent-victoria-metrics has sustained remoteWrite retries for 10 minutes ({{ $value | humanize }}/s). Check VMSingle health and NetworkPolicy.";
            };
          }
          {
            alert = "VMAgentRemoteWriteQueueHigh";
            expr = ''
              (
                vmagent_remotewrite_pending_data_bytes{job="vmagent-victoria-metrics",namespace="${namespace}"}
                /
                clamp_min(vmagent_remotewrite_max_disk_usage_bytes{job="vmagent-victoria-metrics",namespace="${namespace}"}, 1)
              ) > 0.70
            '';
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "VMAgent persistent remoteWrite queue is over 70% full";
              description = "vmagent-victoria-metrics has buffered over 70% of its 1 GiB remoteWrite cap. Once full, oldest samples are dropped.";
            };
          }
          {
            alert = "VMAgentScrapeLimitHit";
            expr = ''
              increase(vm_promscrape_max_scrape_size_exceeded_errors_total{job="vmagent-victoria-metrics",namespace="${namespace}"}[15m]) > 0
              or
              increase(vm_promscrape_scrapes_skipped_by_sample_limit_total{job="vmagent-victoria-metrics",namespace="${namespace}"}[15m]) > 0
            '';
            "for" = "15m";
            labels = phoneWarn;
            annotations = {
              summary = "VMAgent dropped scrapes due to size or sample limits";
              description = "One or more targets exceeded VMAgent's max scrape size (16 MiB global, 64 MiB apiserver) or sampleLimit in the last 15 minutes.";
            };
          }
        ];
      }
      {
        name = "victoria-metrics.vmalert";
        rules = [
          {
            alert = "VMAlertConfigReloadFailed";
            expr = ''max_over_time(vmalert_config_last_reload_successful{job="vmalert-victoria-metrics",namespace="${namespace}"}[5m]) == 0'';
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "VMAlert failed to reload alerting/recording rules";
              description = "vmalert_config_last_reload_successful has been 0 for 10 minutes on vmalert-victoria-metrics.";
            };
          }
          {
            alert = "VMAlertRuleEvaluationErrors";
            expr = ''increase(vmalert_execution_errors_total{job="vmalert-victoria-metrics",namespace="${namespace}"}[5m]) > 0'';
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "VMAlert rule evaluations are failing";
              description = "vmalert-victoria-metrics recorded {{ $value }} rule execution errors in group {{ $labels.group }} over the last 5 minutes.";
            };
          }
          {
            alert = "VMAlertRuleGroupIterationMissed";
            expr = ''increase(vmalert_iteration_missed_total{job="vmalert-victoria-metrics",namespace="${namespace}"}[10m]) > 0'';
            "for" = "10m";
            labels.severity = "warning";
            annotations = {
              summary = "VMAlert is missing rule group evaluation intervals";
              description = "vmalert-victoria-metrics missed {{ $value }} evaluation iterations for group {{ $labels.group }} over the last 10 minutes.";
            };
          }
          {
            alert = "VMAlertNotifiersSendingErrors";
            expr = ''increase(vmalert_alerts_send_errors_total{job="vmalert-victoria-metrics",namespace="${namespace}"}[5m]) > 0'';
            "for" = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "VMAlert is failing to deliver alerts to VMAlertmanager";
              description = "vmalert-victoria-metrics encountered {{ $value }} alert send errors over the last 5 minutes.";
            };
          }
        ];
      }
      {
        name = "victoria-metrics.operator";
        rules = [
          {
            alert = "VictoriaMetricsOperatorDown";
            expr = ''up{job="victoria-metrics-operator",namespace="${namespace}"} == 0 or absent(up{job="victoria-metrics-operator",namespace="${namespace}"})'';
            "for" = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "victoria-metrics-operator is down or not scraped";
              description = "victoria-metrics-operator is unreachable. Because its admission webhook is fail-closed, VM CR updates will be blocked until it recovers.";
            };
          }
          {
            alert = "VictoriaMetricsOperatorReconcileErrors";
            expr = ''sum by (controller) (rate(controller_runtime_reconcile_errors_total{job="victoria-metrics-operator",namespace="${namespace}"}[5m])) > 0'';
            "for" = "10m";
            labels.severity = "warning";
            annotations = {
              summary = "victoria-metrics-operator controller {{ $labels.controller }} has reconcile errors";
              description = "controller_runtime_reconcile_errors_total has been non-zero for 10 minutes ({{ $value | humanize }}/s).";
            };
          }
          {
            alert = "VictoriaMetricsOperatorLogErrors";
            expr = ''sum(rate(operator_log_messages_total{level="error",job="victoria-metrics-operator",namespace="${namespace}"}[5m])) > 0'';
            "for" = "15m";
            labels.severity = "warning";
            annotations = {
              summary = "victoria-metrics-operator is logging errors";
              description = "operator_log_messages_total{level=\"error\"} has been incrementing for 15 minutes.";
            };
          }
          {
            alert = "VictoriaMetricsOperatorHighQueueDepth";
            expr = ''sum by (name) (workqueue_depth{job="victoria-metrics-operator",namespace="${namespace}"}) > 10'';
            "for" = "15m";
            labels.severity = "warning";
            annotations = {
              summary = "victoria-metrics-operator workqueue {{ $labels.name }} depth is high";
              description = "Workqueue {{ $labels.name }} has {{ $value }} pending items for over 15 minutes.";
            };
          }
        ];
      }
      {
        name = "victoria-metrics.backup";
        rules = [
          {
            alert = "VictoriaMetricsBackupJobFailed";
            # Key strictly on the latest CronJob-spawned Job so failed Jobs
            # retained by failedJobsHistoryLimit=3 clear automatically once a
            # newer run starts/succeeds.
            expr = ''
              (
                max by (namespace, job_name) (
                  kube_job_status_failed{namespace="${namespace}",job_name=~"victoria-metrics-backup-[0-9]+"}
                ) > 0
              )
              and on(namespace, job_name)
              (
                max by (namespace, job_name) (
                  kube_job_created{namespace="${namespace}",job_name=~"victoria-metrics-backup-[0-9]+"}
                )
                == on(namespace) group_left()
                max by (namespace) (
                  kube_job_created{namespace="${namespace}",job_name=~"victoria-metrics-backup-[0-9]+"}
                )
              )
            '';
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "Latest nightly VictoriaMetrics backup job {{ $labels.job_name }} failed";
              description = "The most recent Job for CronJob ${namespace}/victoria-metrics-backup failed. Check logs for gc-stale-snapshots and vmbackup-latest.";
            };
          }
          {
            alert = "VictoriaMetricsBackupOverdue";
            expr = ''
              (time() - kube_cronjob_status_last_successful_time{namespace="${namespace}",cronjob="victoria-metrics-backup"}) > 26 * 3600
              or
              absent(kube_cronjob_status_last_successful_time{namespace="${namespace}",cronjob="victoria-metrics-backup"})
            '';
            "for" = "15m";
            labels.severity = "critical";
            annotations = {
              summary = "VictoriaMetrics backup has not succeeded in over 26 hours";
              description = "kube_cronjob_status_last_successful_time for ${namespace}/victoria-metrics-backup is missing or older than 26 hours (nightly schedule is 03:30 UTC; RPO target <= 24h).";
            };
          }
          {
            alert = "VictoriaMetricsBackupWeeklyJobFailed";
            expr = ''
              (
                max by (namespace, job_name) (
                  kube_job_status_failed{namespace="${namespace}",job_name=~"victoria-metrics-backup-weekly-[0-9]+"}
                ) > 0
              )
              and on(namespace, job_name)
              (
                max by (namespace, job_name) (
                  kube_job_created{namespace="${namespace}",job_name=~"victoria-metrics-backup-weekly-[0-9]+"}
                )
                == on(namespace) group_left()
                max by (namespace) (
                  kube_job_created{namespace="${namespace}",job_name=~"victoria-metrics-backup-weekly-[0-9]+"}
                )
              )
            '';
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "Latest weekly VictoriaMetrics backup rotation {{ $labels.job_name }} failed";
              description = "The most recent Job for CronJob ${namespace}/victoria-metrics-backup-weekly failed. Check logs for bootstrap-weekly, rotate-current-to-previous, and snapshot-latest-to-current.";
            };
          }
          {
            alert = "VictoriaMetricsBackupWeeklyOverdue";
            expr = ''
              (time() - kube_cronjob_status_last_successful_time{namespace="${namespace}",cronjob="victoria-metrics-backup-weekly"}) > 8 * 86400
              or
              (
                absent(kube_cronjob_status_last_successful_time{namespace="${namespace}",cronjob="victoria-metrics-backup-weekly"})
                and on() (time() - max(kube_cronjob_created{namespace="${namespace}",cronjob="victoria-metrics-backup-weekly"})) > 8 * 86400
              )
            '';
            "for" = "1h";
            labels = phoneWarn;
            annotations = {
              summary = "Weekly VictoriaMetrics backup rotation has not succeeded in over 8 days";
              description = "CronJob ${namespace}/victoria-metrics-backup-weekly (Sun 04:30 UTC, vmbackup -origin rotation) has no successful run in the last 8 days.";
            };
          }
        ];
      }
    ];
  };
}
