# Native VictoriaMetrics scrape resources matching the live kube-prometheus-stack
# target/pool baseline (HOM-137 PR 2).
#
# All resources carry `app.kubernetes.io/part-of: victoria-metrics` so VMAgent
# selects only this stack's native scrapes (never legacy Prometheus monitors).
# Harbor app metrics are intentionally excluded; Harbor's CNPG database cluster
# (`pg-harbor-rev2`) is retained by the cluster-wide `cnpg-clusters` VMPodScrape.
# Forgejo authenticated scrapes are deferred to PR 9 per the plan.
{
  cartographa,
  lib,
  vars,
  namespace,
  partOfLabels,
}:
let
  inherit ((import ../../../../../../inventory/machines.nix { }).inventory) machines;
  overlay = import ../../../../../cartographa/_offsite-monitoring.nix {
    inherit lib machines vars;
    inherit (cartographa) hosts;
    enableHosts = cartographa.offsiteHostsEnabled;
  };
  offsite = host: overlay.controllers ? ${host};
  offsiteHosts =
    if !cartographa.offsiteScrapes then
      [ ]
    else if !overlay.enableHosts then
      throw "offsite monitoring: enable the hosts before enabling scrapes"
    else if overlay.ready then
      builtins.attrNames overlay.controllers
    else
      throw "offsite monitoring: provision Clan network and key vars for every participant before enabling scrapes";

  lanHosts = builtins.filter (
    name:
    let
      m = machines.${name};
      tags = m.tags or [ ];
    in
    builtins.elem "base" tags
    && !offsite name
    && !(builtins.elem "taghmata" tags)
    && (m.machineClass or "nixos") == "nixos"
    && cartographa.hosts ? ${name}
  ) (builtins.attrNames machines);

  hostOf =
    address:
    let
      names = builtins.filter (n: cartographa.hosts.${n}.ip == address) (
        builtins.attrNames cartographa.hosts
      );
    in
    assert lib.assertMsg (names != [ ]) "lan.resolvers entry ${address} is not in cartographa.hosts";
    builtins.head names;
  resolvers = map hostOf cartographa.lan.resolvers;

  nodeExporterPort = 9100;
  blockyProxyPort = 4001;
  smartctlExporterPort = 9633;

  # Hosts running the smartctl exporter (modules/rites/disk-health.nix), the
  # live ones only.
  diskHosts = builtins.filter (name: cartographa.hosts ? ${name}) (
    builtins.attrNames cartographa.disks
  );

  meta = {
    inherit namespace;
    labels = partOfLabels;
  };

  keepMetrics = names: [
    {
      sourceLabels = [ "__name__" ];
      regex = builtins.concatStringsSep "|" names;
      action = "keep";
    }
  ];

  # Common relabels for all three standalone VMNodeScrape kubelet endpoints so
  # job="kubelet", metrics_path, node, and endpoint match kube-prometheus-stack.
  kubeletBaseRelabels = [
    {
      action = "replace";
      sourceLabels = [ "__metrics_path__" ];
      targetLabel = "metrics_path";
    }
    {
      action = "replace";
      sourceLabels = [ "__meta_kubernetes_node_name" ];
      targetLabel = "node";
    }
    {
      action = "replace";
      replacement = "kubelet";
      targetLabel = "job";
    }
    {
      action = "replace";
      replacement = "https-metrics";
      targetLabel = "endpoint";
    }
  ];

  kubeletTls = {
    caFile = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt";
    insecureSkipVerify = true;
  };

  garageAdminScrape = cluster: {
    metadata = meta;
    spec = {
      namespaceSelector.matchNames = [ "garage-operator" ];
      selector.matchLabels = {
        "garage-monitoring/cluster" = cluster;
        "garage-monitoring/role" = "admin-metrics";
      };
      endpoints = [
        {
          port = "admin";
          path = "/metrics";
          scheme = "http";
          interval = "30s";
          scrapeTimeout = "15s";
          relabelConfigs = [
            {
              action = "replace";
              sourceLabels = [ "__address__" ];
              regex = ".*";
              replacement = cluster;
              targetLabel = "garage_cluster";
            }
            {
              action = "replace";
              sourceLabels = [ "__meta_kubernetes_pod_node_name" ];
              targetLabel = "node";
            }
          ];
        }
      ];
    };
  };

  garageCensusScrape = cluster: {
    metadata = meta;
    spec = {
      namespaceSelector.matchNames = [ "garage-operator" ];
      selector.matchLabels = {
        "app.kubernetes.io/name" = "garage-block-census";
        "garage-monitoring/cluster" = cluster;
      };
      podMetricsEndpoints = [
        {
          port = "metrics";
          path = "/metrics.txt";
          interval = "60s";
          relabelConfigs = [
            {
              action = "replace";
              replacement = "garage-operator/${cluster}-block-census";
              targetLabel = "job";
            }
            {
              action = "replace";
              sourceLabels = [ "__address__" ];
              regex = ".*";
              replacement = cluster;
              targetLabel = "garage_cluster";
            }
            {
              action = "replace";
              sourceLabels = [ "__meta_kubernetes_pod_node_name" ];
              targetLabel = "node";
            }
          ];
        }
      ];
    };
  };
in
{
  # Standalone VMNodeScrapes for all three kubelet endpoints: does not rely on
  # Prometheus Operator's synthetic kube-system/prometheus-kubelet Service, so
  # scraping continues uninterrupted when PR 7 retires kube-prometheus-stack.
  vmNodeScrapes = {
    kubelet = {
      metadata = meta;
      spec = {
        scheme = "https";
        port = "10250";
        path = "/metrics";
        interval = "30s";
        honorLabels = true;
        honorTimestamps = true;
        bearerTokenFile = "/var/run/secrets/kubernetes.io/serviceaccount/token";
        tlsConfig = kubeletTls;
        relabelConfigs = kubeletBaseRelabels;
        # Matches prometheus-stack/default.nix: replace instance with node name.
        metricRelabelConfigs = [
          {
            action = "replace";
            sourceLabels = [ "node" ];
            targetLabel = "instance";
          }
        ];
      };
    };

    kubelet-cadvisor = {
      metadata = meta;
      spec = {
        scheme = "https";
        port = "10250";
        path = "/metrics/cadvisor";
        interval = "10s";
        honorLabels = true;
        honorTimestamps = true;
        bearerTokenFile = "/var/run/secrets/kubernetes.io/serviceaccount/token";
        tlsConfig = kubeletTls;
        relabelConfigs = kubeletBaseRelabels;
        # Exact cAdvisor drops ported from kube-prometheus-stack 94.6.0.
        metricRelabelConfigs = [
          {
            action = "drop";
            sourceLabels = [ "__name__" ];
            regex = "container_cpu_(cfs_throttled_seconds_total|load_average_10s|system_seconds_total|user_seconds_total)";
          }
          {
            action = "drop";
            sourceLabels = [ "__name__" ];
            regex = "container_fs_(io_current|io_time_seconds_total|io_time_weighted_seconds_total|reads_merged_total|sector_reads_total|sector_writes_total|writes_merged_total)";
          }
          {
            action = "drop";
            sourceLabels = [ "__name__" ];
            regex = "container_memory_mapped_file";
          }
          {
            action = "drop";
            sourceLabels = [ "__name__" ];
            regex = "container_(file_descriptors|tasks_state|threads_max)";
          }
          {
            action = "drop";
            sourceLabels = [
              "__name__"
              "scope"
            ];
            regex = "container_memory_failures_total;hierarchy";
          }
          {
            action = "drop";
            sourceLabels = [
              "__name__"
              "interface"
            ];
            regex = "container_network_.*;(cali|cilium|cni|lxc|nodelocaldns|tunl).*";
          }
          {
            action = "drop";
            sourceLabels = [ "__name__" ];
            regex = "container_spec.*";
          }
          {
            action = "drop";
            sourceLabels = [
              "id"
              "pod"
            ];
            regex = ".+;";
          }
        ];
      };
    };

    kubelet-probes = {
      metadata = meta;
      spec = {
        scheme = "https";
        port = "10250";
        path = "/metrics/probes";
        interval = "30s";
        honorLabels = true;
        honorTimestamps = true;
        bearerTokenFile = "/var/run/secrets/kubernetes.io/serviceaccount/token";
        tlsConfig = kubeletTls;
        relabelConfigs = kubeletBaseRelabels;
      };
    };

    # RKE2's embedded etcd, exposed on <node-ip>:2381 by
    # `--etcd-expose-metrics=true` (modules/stc/_taghmata.nix fabricator extraFlags).
    # Node discovery via the fabricator role's `role=control-plane` label, so
    # HOM-214 (luna/sol demoted, new VM added) is picked up without touching
    # this list; job="etcd" and node=<hostname> match the etcd-mixin alerts in
    # _custom-rules.nix (vm-etcd).
    etcd = {
      metadata = meta;
      spec = {
        scheme = "http";
        port = "2381";
        path = "/metrics";
        interval = "30s";
        scrapeTimeout = "10s";
        honorLabels = true;
        honorTimestamps = true;
        selector.matchLabels."role" = "control-plane";
        relabelConfigs = [
          {
            action = "replace";
            sourceLabels = [ "__meta_kubernetes_node_name" ];
            targetLabel = "node";
          }
          {
            action = "replace";
            replacement = "etcd";
            targetLabel = "job";
          }
        ];
      };
    };
  };

  vmServiceScrapes = {
    # Kubernetes API server with both le-thinning rules and the seven dropped
    # histogram bucket families (SLI buckets kept for availability/burnrate rules).
    kubernetes-apiserver = {
      metadata = meta;
      spec = {
        jobLabel = "component";
        namespaceSelector.matchNames = [ "default" ];
        selector.matchLabels = {
          component = "apiserver";
          provider = "kubernetes";
        };
        endpoints = [
          {
            port = "https";
            scheme = "https";
            # Live apiserver /metrics is ~17.8 MB (> 16 MiB global default);
            # raise the cap for this endpoint only while keeping VMAgent global
            # promscrape.maxScrapeSize at 16 MiB.
            max_scrape_size = "64MiB";
            bearerTokenFile = "/var/run/secrets/kubernetes.io/serviceaccount/token";
            tlsConfig = {
              caFile = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt";
              serverName = "kubernetes";
              insecureSkipVerify = false;
            };
            metricRelabelConfigs = [
              {
                action = "drop";
                sourceLabels = [
                  "__name__"
                  "le"
                ];
                regex = ''(etcd_request|apiserver_request_slo|apiserver_request_sli|apiserver_request)_duration_seconds_bucket;(0\.15|0\.2|0\.3|0\.35|0\.4|0\.45|0\.6|0\.7|0\.8|0\.9|1\.25|1\.5|1\.75|2|3|3\.5|4|4\.5|6|7|8|9|15|20|40|45|50)(\.0)?'';
              }
              {
                action = "drop";
                sourceLabels = [
                  "__name__"
                  "le"
                ];
                regex = ''apiserver_watch_events_dispatch_duration_seconds_bucket;(0\.0005|0\.005|0\.025|0\.05|0\.25|0\.5|2\.5)'';
              }
              {
                action = "drop";
                sourceLabels = [ "__name__" ];
                regex = lib.concatStringsSep "|" [
                  "apiserver_request_duration_seconds_bucket"
                  "etcd_request_duration_seconds_bucket"
                  "apiserver_request_body_size_bytes_bucket"
                  "apiserver_watch_list_duration_seconds_bucket"
                  "apiserver_watch_cache_read_wait_seconds_bucket"
                  "apiserver_response_sizes_bucket"
                  "apiserver_watch_events_sizes_bucket"
                ];
              }
            ];
          }
        ];
      };
    };

    # Cluster node-exporter DaemonSet (keeps job="node-exporter" via jobLabel).
    node-exporter = {
      metadata = meta;
      spec = {
        jobLabel = "jobLabel";
        namespaceSelector.matchNames = [ namespace ];
        selector.matchLabels = {
          "app.kubernetes.io/instance" = "kube-prometheus-stack";
          "app.kubernetes.io/name" = "prometheus-node-exporter";
        };
        endpoints = [
          {
            port = "http-metrics";
            scheme = "http";
            # The node name as `node`, so per-node rules (vm-backups' BorgBackupMissing
            # for the RKE2 servers, HOM-163) can select a host; `instance` is only the
            # pod IP:port. A `node` label inside a textfile .prom (etcd-snapshot-backup)
            # becomes `exported_node` with the same value.
            relabelConfigs = [
              {
                action = "replace";
                sourceLabels = [ "__meta_kubernetes_pod_node_name" ];
                targetLabel = "node";
              }
            ];
          }
        ];
      };
    };

    # kube-state-metrics (includes customResourceState BackupVolume metrics).
    kube-state-metrics = {
      metadata = meta;
      spec = {
        jobLabel = "app.kubernetes.io/name";
        namespaceSelector.matchNames = [ namespace ];
        selector.matchLabels = {
          "app.kubernetes.io/instance" = "kube-prometheus-stack";
          "app.kubernetes.io/name" = "kube-state-metrics";
        };
        endpoints = [
          {
            port = "http";
            honorLabels = true;
          }
        ];
      };
    };

    grafana = {
      metadata = meta;
      spec = {
        jobLabel = "app.kubernetes.io/name";
        namespaceSelector.matchNames = [ namespace ];
        selector.matchLabels = {
          "app.kubernetes.io/instance" = "kube-prometheus-stack";
          "app.kubernetes.io/name" = "grafana";
        };
        endpoints = [
          {
            port = "http-web";
            path = "/metrics";
            scheme = "http";
            honorLabels = true;
          }
        ];
      };
    };

    cert-manager = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "cert-manager" ];
        selector.matchLabels = {
          "app.kubernetes.io/component" = "controller";
          "app.kubernetes.io/name" = "cert-manager";
        };
        endpoints = [
          {
            port = "http-metrics";
            interval = "5m";
            honorLabels = true;
            metricRelabelConfigs = keepMetrics [
              "certmanager_certificate_expiration_timestamp_seconds"
              "certmanager_certificate_ready_status"
            ];
          }
        ];
      };
    };

    trivy-operator = {
      metadata = meta;
      spec = {
        jobLabel = "app.kubernetes.io/name";
        namespaceSelector.matchNames = [ "trivy-system" ];
        selector.matchLabels = {
          "app.kubernetes.io/name" = "trivy-operator";
          "app.kubernetes.io/instance" = "trivy-operator";
        };
        endpoints = [
          {
            port = "metrics";
            interval = "2m";
            scrapeTimeout = "30s";
            # The vuln_id series (all severities, before the relabel below)
            # make the response ~31 MB for ~260 reports; vmagent's global
            # -promscrape.maxScrapeSize (16MiB) failed every scrape (TargetDown,
            # VMAgentScrapeLimitHit) and left the Trivy alerts without data.
            max_scrape_size = "64MiB";
            # Keep the report's namespace rather than the exporter namespace.
            honorLabels = true;
            metricRelabelConfigs = [
              {
                # Keep detailed series only for the fixable Critical alert.
                # Aggregate counts still include all severities and unfixed CVEs.
                action = "drop";
                sourceLabels = [
                  "__name__"
                  "severity"
                  "fixed_version"
                ];
                regex = "trivy_vulnerability_id;((High|Medium|Low|Unknown);.*|Critical;)";
              }
            ];
          }
        ];
      };
    };

    reloader = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "reloader" ];
        selector.matchLabels = {
          "app.kubernetes.io/name" = "reloader";
          "app.kubernetes.io/instance" = "reloader";
        };
        endpoints = [
          {
            port = "http";
            path = "/metrics";
            # Reloader serves plain HTTP on 9090 (unlike descheduler's HTTPS).
            scheme = "http";
            interval = "30s";
            scrapeTimeout = "10s";
            relabelConfigs = [
              {
                action = "replace";
                replacement = "reloader";
                targetLabel = "job";
              }
            ];
          }
        ];
      };
    };

    descheduler = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "descheduler" ];
        selector.matchLabels = {
          "app.kubernetes.io/name" = "descheduler";
          "app.kubernetes.io/instance" = "descheduler";
        };
        endpoints = [
          {
            port = "http-metrics";
            path = "/metrics";
            scheme = "https";
            interval = "30s";
            scrapeTimeout = "10s";
            # The descheduler serves /metrics over HTTPS with a self-signed
            # cert (same endpoint as its liveness probe).
            tlsConfig.insecureSkipVerify = true;
            relabelConfigs = [
              {
                action = "replace";
                replacement = "descheduler";
                targetLabel = "job";
              }
            ];
          }
        ];
      };
    };

    longhorn = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "longhorn-system" ];
        selector.matchLabels.app = "longhorn-manager";
        endpoints = [
          {
            port = "manager";
            interval = "2m";
            scrapeTimeout = "60s";
            metricRelabelConfigs = keepMetrics [
              "longhorn_volume_robustness"
              "longhorn_node_storage_usage_bytes"
              "longhorn_node_storage_capacity_bytes"
            ];
          }
        ];
      };
    };

    garage-main-admin = garageAdminScrape "garage-main";
    garage-backup-admin = garageAdminScrape "garage-backup";

    # Requires ClusterRoleBinding garage-operator-metrics-reader-vmagent.
    garage-operator = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "garage-operator" ];
        selector.matchLabels = {
          "app.kubernetes.io/component" = "metrics";
          "app.kubernetes.io/instance" = "garage-operator";
          "app.kubernetes.io/name" = "garage-operator";
          control-plane = "controller-manager";
        };
        endpoints = [
          {
            port = "https";
            path = "/metrics";
            scheme = "https";
            interval = "30s";
            scrapeTimeout = "10s";
            bearerTokenFile = "/var/run/secrets/kubernetes.io/serviceaccount/token";
            tlsConfig.insecureSkipVerify = true;
          }
        ];
      };
    };

    ncps = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "ncps" ];
        selector.matchLabels = {
          "app.kubernetes.io/instance" = "ncps";
          "app.kubernetes.io/name" = "ncps";
        };
        endpoints = [
          {
            port = "http";
            path = "/metrics";
            interval = "30s";
            scrapeTimeout = "10s";
          }
        ];
      };
    };

    ncps-redis-haproxy = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "ncps" ];
        selector.matchLabels = {
          "app.kubernetes.io/instance" = "ncps-redis-haproxy";
          "app.kubernetes.io/name" = "haproxy";
        };
        endpoints = [
          {
            port = "prometheus";
            path = "/metrics";
            scheme = "http";
            interval = "30s";
          }
        ];
      };
    };

    # Self-monitoring for victoria-metrics-operator (PR 1 Helm chart) and prober.
    victoria-metrics-operator = {
      metadata = meta;
      spec = {
        jobLabel = "app.kubernetes.io/name";
        namespaceSelector.matchNames = [ namespace ];
        selector.matchLabels = {
          "app.kubernetes.io/instance" = "victoria-metrics-operator";
          "app.kubernetes.io/name" = "victoria-metrics-operator";
        };
        endpoints = [
          {
            port = "http";
            path = "/metrics";
            interval = "30s";
          }
        ];
      };
    };

    victoria-metrics-prober = {
      metadata = meta;
      spec = {
        jobLabel = "app.kubernetes.io/name";
        namespaceSelector.matchNames = [ namespace ];
        selector.matchLabels."app.kubernetes.io/name" = "victoria-metrics-prober";
        endpoints = [
          {
            port = "metrics";
            path = "/metrics";
            interval = "30s";
          }
        ];
      };
    };

    # Exportarr (HOM-268): one exporter per *arr app in yarr; the `app` label
    # names the app. 60s leaves headroom for a slow fan-out scrape. v2.3.0
    # fails the whole scrape when the app is unreachable, so up==0 covers the
    # exporter and the app alike (vm-exportarr rules in _custom-rules.nix).
    # Whitelist only what the rules and their runbooks use.
    exportarr = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "yarr" ];
        selector.matchLabels."app.kubernetes.io/name" = "exportarr";
        endpoints = [
          {
            port = "metrics";
            path = "/metrics";
            scheme = "http";
            interval = "60s";
            scrapeTimeout = "55s";
            relabelConfigs = [
              {
                action = "replace";
                replacement = "exportarr";
                targetLabel = "job";
              }
              {
                action = "replace";
                sourceLabels = [ "__meta_kubernetes_service_label_app_kubernetes_io_component" ];
                targetLabel = "app";
              }
            ];
            metricRelabelConfigs = keepMetrics [
              "sonarr_system_status"
              "radarr_system_status"
              "lidarr_system_status"
              "prowlarr_system_status"
              "sonarr_system_health_issues"
              "radarr_system_health_issues"
              "lidarr_system_health_issues"
              "prowlarr_system_health_issues"
              "prowlarr_indexer_unavailable"
              "sonarr_rootfolder_freespace_bytes"
              "radarr_rootfolder_freespace_bytes"
              "lidarr_rootfolder_freespace_bytes"
              "sabnzbd_queue_length"
              "sabnzbd_speed_bps"
              "sabnzbd_paused"
            ];
          }
        ];
      };
    };
  };

  vmPodScrapes = {
    # CoreDNS scraped directly by pod label (`k8s-app=kube-dns`, port `tcp-9153`)
    # so it does not depend on kube-prometheus-stack's `kube-system/prometheus-coredns`
    # headless Service (removed in PR 7).
    coredns = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "kube-system" ];
        selector.matchLabels."k8s-app" = "kube-dns";
        podMetricsEndpoints = [
          {
            port = "tcp-9153";
            path = "/metrics";
            interval = "30s";
            relabelConfigs = [
              {
                action = "replace";
                replacement = "coredns";
                targetLabel = "job";
              }
            ];
          }
        ];
      };
    };

    argocd-application-controller = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "argocd" ];
        selector.matchLabels."app.kubernetes.io/name" = "argocd-application-controller";
        podMetricsEndpoints = [
          {
            port = "metrics";
            interval = "1m";
            relabelConfigs = [
              {
                action = "replace";
                replacement = "observability/argocd-application-controller";
                targetLabel = "job";
              }
            ];
            metricRelabelConfigs = keepMetrics [
              "argocd_app_info"
              "argocd_app_sync_total"
            ];
          }
        ];
      };
    };

    cloudnative-pg = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "cnpg-system" ];
        selector.matchLabels = {
          "app.kubernetes.io/instance" = "cloudnative-pg";
          "app.kubernetes.io/name" = "cloudnative-pg";
        };
        podMetricsEndpoints = [
          {
            port = "metrics";
            relabelConfigs = [
              {
                action = "replace";
                replacement = "cnpg-system/cloudnative-pg";
                targetLabel = "job";
              }
            ];
          }
        ];
      };
    };

    # Requests per app, for the unused-app report (HOM-350). Only that one
    # metric: about 310 series on 2026-12-30, one per service, code, method and protocol.
    # `app` is `<namespace>-<service>-<port>@kubernetes`; `service` is taken.
    traefik = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "kube-system" ];
        selector.matchLabels."app.kubernetes.io/name" = "rke2-traefik";
        podMetricsEndpoints = [
          {
            port = "metrics";
            path = "/metrics";
            scheme = "http";
            interval = "60s";
            relabelConfigs = [
              {
                action = "replace";
                replacement = "traefik";
                targetLabel = "job";
              }
            ];
            metricRelabelConfigs = keepMetrics [ "traefik_service_requests_total" ] ++ [
              {
                action = "replace";
                sourceLabels = [ "service" ];
                targetLabel = "app";
              }
              {
                action = "labeldrop";
                regex = "service";
              }
            ];
          }
        ];
      };
    };

    # All CloudNativePG database instances across every namespace (including
    # harbor/pg-harbor-rev2), mirroring CNPG's auto-generated PodMonitors
    # (`job = "<namespace>/<cluster>"`).
    cnpg-clusters = {
      metadata = meta;
      spec = {
        namespaceSelector.any = true;
        selector.matchLabels."cnpg.io/podRole" = "instance";
        podMetricsEndpoints = [
          {
            port = "metrics";
            relabelConfigs = [
              # The restore tests' throwaways (HOM-174) are no databases to
              # watch, and their alerts would page for nothing.
              {
                action = "drop";
                sourceLabels = [ "__meta_kubernetes_namespace" ];
                regex = "restore-tests";
              }
              {
                action = "replace";
                sourceLabels = [ "__meta_kubernetes_pod_name" ];
                targetLabel = "pod";
              }
              {
                action = "replace";
                sourceLabels = [
                  "__meta_kubernetes_namespace"
                  "__meta_kubernetes_pod_label_cnpg_io_cluster"
                ];
                separator = "/";
                targetLabel = "job";
              }
            ];
            metricRelabelConfigs = [
              {
                action = "replace";
                sourceLabels = [ "cluster" ];
                targetLabel = "cnpg_cluster";
              }
            ];
          }
        ];
      };
    };

    garage-main-block-census = garageCensusScrape "garage-main";
    garage-backup-block-census = garageCensusScrape "garage-backup";

    ncps-redis = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "ncps" ];
        selector.matchLabels = {
          app = "ncps-redis";
          role = "replication";
        };
        podMetricsEndpoints = [
          {
            port = "redis-exporter";
            relabelConfigs = [
              {
                action = "replace";
                replacement = "ncps/ncps-redis";
                targetLabel = "job";
              }
            ];
          }
        ];
      };
    };

    redis-operator = {
      metadata = meta;
      spec = {
        namespaceSelector.matchNames = [ "redis-operator" ];
        selector.matchLabels.name = "redis-operator";
        podMetricsEndpoints = [
          {
            port = "metrics";
            relabelConfigs = [
              {
                action = "replace";
                replacement = "redis-operator/redis-operator";
                targetLabel = "job";
              }
            ];
          }
        ];
      };
    };
  };

  # Non-cluster LAN `<host>-node` targets, conditional #140 offsite ULA targets
  # (via servitor GET-only :9310 proxy), and the three LAN Blocky metrics proxies.
  vmStaticScrapes =
    builtins.listToAttrs (
      map (
        host:
        let
          isOffsite = offsite host;
          target =
            if isOffsite then
              overlay.target host
            else
              "${cartographa.hosts.${host}.ip}:${toString nodeExporterPort}";
          job = "${host}-node";
        in
        {
          name = job;
          value = {
            metadata = meta;
            spec = {
              jobName = job;
              targetEndpoints = [
                (
                  {
                    targets = [ target ];
                    labels = { inherit host; };
                    interval = "30s";
                    scrapeTimeout = "10s";
                    scheme = "http";
                    path = "/metrics";
                    relabelConfigs = [
                      {
                        action = "replace";
                        sourceLabels = [ "__address__" ];
                        regex = ".*";
                        replacement = host;
                        targetLabel = "instance";
                      }
                    ];
                  }
                  // lib.optionalAttrs isOffsite {
                    proxyURL = overlay.proxyUrl;
                    honorTimestamps = false;
                    max_scrape_size = "5MB";
                    sampleLimit = 10000;
                    metricRelabelConfigs = [
                      {
                        action = "keep";
                        sourceLabels = [ "__name__" ];
                        regex = "(node_|process_|go_|promhttp_).*";
                      }
                    ];
                  }
                )
              ];
            };
          };
        }
      ) (lanHosts ++ offsiteHosts)
    )
    // builtins.listToAttrs (
      map (
        host:
        let
          job = "${host}-blocky";
        in
        {
          name = job;
          value = {
            metadata = meta;
            spec = {
              jobName = job;
              targetEndpoints = [
                {
                  targets = [ "${cartographa.hosts.${host}.ip}:${toString blockyProxyPort}" ];
                  labels = { inherit host; };
                  interval = "30s";
                  scrapeTimeout = "10s";
                  scheme = "http";
                  path = "/metrics";
                  relabelConfigs = [
                    {
                      action = "replace";
                      sourceLabels = [ "__address__" ];
                      regex = ".*";
                      replacement = host;
                      targetLabel = "instance";
                    }
                  ];
                }
              ];
            };
          };
        }
      ) resolvers
    )
    // lib.optionalAttrs (diskHosts != [ ]) {
      # SMART (HOM-70): one job for every bare-metal host, `host` names the
      # machine; the rules are vm-disk-health in _custom-rules.nix.
      smartctl = {
        metadata = meta;
        spec = {
          jobName = "smartctl";
          targetEndpoints = map (host: {
            targets = [ "${cartographa.hosts.${host}.ip}:${toString smartctlExporterPort}" ];
            labels = { inherit host; };
            interval = "60s";
            # The exporter runs smartctl during the scrape when its cache is
            # older than a minute.
            scrapeTimeout = "30s";
            scheme = "http";
            path = "/metrics";
            relabelConfigs = [
              {
                action = "replace";
                sourceLabels = [ "__address__" ];
                regex = ".*";
                replacement = host;
                targetLabel = "instance";
              }
            ];
          }) diskHosts;
        };
      };
    }
    // lib.optionalAttrs (builtins.elem "titan" lanHosts) {
      titan-incus = {
        metadata = meta;
        spec = {
          jobName = "titan-incus";
          targetEndpoints = [
            {
              targets = [ "${cartographa.hosts.titan.ip}:8444" ];
              interval = "30s";
              scrapeTimeout = "10s";
              scheme = "https";
              path = "/1.0/metrics";
              # The metrics listener has no client authentication and accepts
              # only cluster source IPs (machines/titan/configuration.nix).
              tlsConfig.insecureSkipVerify = true; # Self-signed certificate on a raw LAN IP.
              relabelConfigs = [
                {
                  targetLabel = "host";
                  replacement = "titan";
                }
              ];
            }
          ];
        };
      };
    };
}
