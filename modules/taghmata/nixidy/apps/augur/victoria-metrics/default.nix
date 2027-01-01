# HOM-137: production VictoriaMetrics, independent Watchdog and nightly backup.
#
# Prerequisites before syncing this app:
#   1. PR 1 (`victoria-metrics-crds` + `victoria-metrics-operator`) synced and
#      webhook admission verified live.
#   2. Part A (`manjo/hom137-lucius-disks`) applied via tofunix + lucius deployed
#      so `/mnt/victoria-metrics/data` exists on `scsi1`.
#   3. Snapshot/admin auth var (`victoria-metrics-snapshot-auth`) is generated
#      and committed; rendering fails closed if it is missing.
#   4. The second hosted Healthchecks email check (1m period, 5m grace) exists
#      and its ping URL is in the `victoria-metrics-heartbeat` var (reliquary);
#      rendering fails closed if it is missing.
{ ... }: {
  nixidy.envs.prod.apps.victoria-metrics =
    {
      config,
      cartographa,
      lib,
      vars,
      ...
    }:
    let
      namespace = "observability";
      domain = config.noosphere.domain;
      traefikPeer = {
        namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "kube-system";
        podSelector.matchLabels = {
          "app.kubernetes.io/name" = "rke2-traefik";
          "app.kubernetes.io/instance" = "rke2-traefik-kube-system";
        };
      };

      vmPodSelector = name: {
        matchLabels = {
          "app.kubernetes.io/name" = name;
          "app.kubernetes.io/instance" = "victoria-metrics";
        };
      };

      adminIngress = subdomain: linkPath: glance: {
        inherit namespace;
        host = "${subdomain}.${domain}";
        tlsSecret = "${subdomain}-tls";
        sso.groups = [ "admin" ];
        glance = glance // {
          category = "observability";
          url = "https://${subdomain}.${domain}${linkPath}";
        };
      };

      vmVersion = "v1.157.0";
      vlVersion = "v1.55.0";
      vlName = "victoria-logs";
      vlService = "vlsingle-${vlName}";
      vlPort = 9428;
      vlURL = "http://${vlService}.${namespace}.svc.cluster.local:${toString vlPort}";
      journalIngest = import ./_journal-ingest.nix {
        inherit
          lib
          vars
          traefikPeer
          vlURL
          vmVersion
          ;
      };
      # Same pinned stock Python image used by apps/cogitator/memos (HOM-137 N5).
      pythonImage = "python:3.14-alpine@sha256:9585527f17c3a40b81ccc6ddaedf7c50752e761dab54968009f7a4b634d4cc67";

      partOfLabels = {
        "app.kubernetes.io/part-of" = "victoria-metrics";
      };

      # Bounded ArgoCD sync retry policy (HOM-137 N12, matches PR 1).
      retry = {
        limit = 5;
        backoff = {
          duration = "30s";
          factor = 2;
          maxDuration = "5m";
        };
      };

      # Fail-closed SopsSecret: never render VMSingle without snapshot/admin
      # endpoint authentication (`delete_series`, `/snapshot/*`, etc.).
      snapshotAuthSecretName = "victoria-metrics-snapshot-auth";
      snapshotAuthYaml = vars.shared snapshotAuthSecretName snapshotAuthSecretName;
      snapshotAuthKeyFile = "file:///etc/vm/snapshot-auth/key";
      snapshotAuthManifest =
        assert lib.assertMsg (builtins.pathExists snapshotAuthYaml)
          "victoria-metrics: missing ${toString snapshotAuthYaml}; run `clan vars generate luna --generator ${snapshotAuthSecretName}` before rendering";
        builtins.readFile snapshotAuthYaml;

      pve2Pool = import ../../_pve2-pool.nix;
      luciusTolerations = pve2Pool.tolerations;
      luciusNodeSelector = {
        "kubernetes.io/hostname" = "lucius";
        "taghmata.omnissiah.uk/node-pool" = "pve2";
      };
      luciusStorageSecurityContext = {
        runAsNonRoot = true;
        runAsUser = 1000;
        runAsGroup = 1000;
        fsGroup = 1000;
        fsGroupChangePolicy = "OnRootMismatch";
        seccompProfile.type = "RuntimeDefault";
      };
      luciusAffinity = {
        nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
          {
            matchExpressions = [
              {
                key = "kubernetes.io/hostname";
                operator = "In";
                values = [ "lucius" ];
              }
              {
                key = "taghmata.omnissiah.uk/node-pool";
                operator = "In";
                values = [ "pve2" ];
              }
            ];
          }
        ];
      };

      # Terra fails the memory headroom gate (PR 1); keep shadow singletons on
      # luna rather than evicting workloads on pressured nodes (Pending > OOM).
      # Pinned by hostname only: luna is a worker since HOM-214, so the old
      # control-plane nodeSelector would leave these Pending.
      lunaAffinity = {
        nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
          {
            matchExpressions = [
              {
                key = "kubernetes.io/hostname";
                operator = "In";
                values = [ "luna" ];
              }
            ];
          }
        ];
      };

      reloaderResources = {
        requests = {
          cpu = "10m";
          memory = "24Mi";
        };
        limits = {
          cpu = "100m";
          memory = "64Mi";
        };
      };

      scrapes = import ./_scrapes.nix {
        inherit
          cartographa
          lib
          vars
          namespace
          partOfLabels
          ;
      };
      prober = import ./_prober.nix {
        inherit
          cartographa
          namespace
          partOfLabels
          pythonImage
          lunaAffinity
          vlURL
          ;
      };
      # Site probes (HOM-72): every Ingress of the env, plus the public sites.
      probes = import ./_probes.nix { inherit lib; };
      siteIngresses =
        # `objects` has the Ingresses that charts render too. This app's own
        # are read from the typed resources: its `objects` hold the VMProbe
        # built from this list, so that would recurse.
        lib.attrValues config.applications.victoria-metrics.resources.ingresses
        ++ lib.concatMap (app: lib.filter (o: (o.kind or null) == "Ingress") app.objects) (
          lib.attrValues (removeAttrs config.applications [ "victoria-metrics" ])
        );
      siteProbes = probes.resources {
        inherit namespace partOfLabels;
        ingresses = siteIngresses;
        vpsIP = cartographa.hosts.cypramundi.ip;
        labDomain = cartographa.lab.domain;
      };
      backup = import ./_backup.nix {
        inherit
          namespace
          partOfLabels
          pythonImage
          vmVersion
          luciusAffinity
          luciusTolerations
          lunaAffinity
          snapshotAuthSecretName
          ;
      };
      customRules = import ./_custom-rules.nix {
        inherit
          cartographa
          lib
          vars
          namespace
          partOfLabels
          vlService
          probes
          ;
        lanSiteCount = lib.length (lib.attrNames (probes.lanSites siteIngresses));
      };
      vmHealthRules = import ./_vm-health-rules.nix {
        inherit namespace partOfLabels;
      };
      upstreamRules = import ./_upstream-rules.nix {
        inherit lib namespace partOfLabels;
      };
      runbooks = import ./_runbooks.nix { inherit lib; };
      # Our rule sets get runbook_url (HOM-85). `cnpg` is ours but generated
      # into _upstream-rules.json with the kube-prometheus sets, which keep
      # their own upstream runbook URLs.
      ownRules = customRules // vmHealthRules // endOfLifeRules // { inherit (upstreamRules) cnpg; };
      # End-of-life tracking (HOM-191): its own file, apart from _custom-rules.nix.
      endOfLife = import ./_end-of-life.nix { inherit lib; };
      endOfLifeRules.vm-end-of-life = endOfLife.vmRule {
        inherit (cartographa) eol;
        dates = cartographa.eolDates;
        meta = {
          inherit namespace;
          labels = partOfLabels;
        };
        # Every other app's objects: this one renders no tracked product,
        # and reading its own would recurse.
        entries = endOfLife.inventory {
          inherit (cartographa) eol;
          applications = builtins.removeAttrs config.applications [ "victoria-metrics" ];
          rke2Version = import ../../../../rke2/_version.nix;
          flakeLock = builtins.fromJSON (builtins.readFile ../../../../../../flake.lock);
        };
      };

      # HOM-137 N1 / B-M1: stamp `alert_source = "vmalert"` on alerting rules
      # only. Never use VMAlert `externalLabels`, which vmalert also merges into
      # every recording-rule series in the TSDB.
      tagAlertRules = lib.mapAttrs (
        _: vmRule:
        vmRule
        // {
          spec = vmRule.spec // {
            groups = map (
              group:
              group
              // {
                rules = map (
                  rule:
                  if rule ? alert then
                    rule
                    // {
                      labels = (rule.labels or { }) // {
                        alert_source = "vmalert";
                      };
                    }
                  else
                    rule
                ) (group.rules or [ ]);
              }
            ) (vmRule.spec.groups or [ ]);
          };
        }
      );

      ntfySecretName = "alertmanager-ntfy";
      heartbeatSecretName = "victoria-metrics-heartbeat";
      # Fail closed like the snapshot auth: no render without the second check.
      heartbeatYaml = vars.shared heartbeatSecretName heartbeatSecretName;
      heartbeatManifest =
        assert lib.assertMsg (builtins.pathExists heartbeatYaml)
          "victoria-metrics: missing ${toString heartbeatYaml}; run `wl-paste -n | clan vars set luna ${heartbeatSecretName}/url` with the second Healthchecks check's ping URL before rendering";
        builtins.readFile heartbeatYaml;
      # Retain the shared ntfy Secret in its existing Argo app. The hosted
      # heartbeat stays separate so old pings cannot mask a failed new path.
      deliverySecrets = [
        ntfySecretName
        heartbeatSecretName
      ];
      ntfyReceiver = import ../_ntfy-receiver.nix {
        inherit lib vars;
        credentialsFile = "/etc/vm/secrets/${ntfySecretName}/token";
      };
      deliveryConfig =
        assert lib.assertMsg (builtins.pathExists (
          vars.shared "ntfy-access" ntfySecretName
        )) "VictoriaMetrics delivery needs the ntfy SopsSecret";
        ''
          global:
            resolve_timeout: 5m

          route:
            receiver: "null"
            group_by:
              - namespace
            group_wait: 30s
            group_interval: 5m
            repeat_interval: 12h
            routes:
              - receiver: heartbeat
                matchers:
                  - alertname = "Watchdog"
                  - alert_source = "prober"
                group_by:
                  - alertname
                group_wait: 0s
                group_interval: 1m
                repeat_interval: 1m
              # Trivy (HOM-222): one notification listing every running image
              # with fixable Critical CVEs; re-sent when the list changes, else
              # weekly. Before the generic routes so it never repeats every 3h/12h.
              - receiver: ntfy-warning
                matchers:
                  - alertname = "TrivyRunningImageFixableCritical"
                group_by:
                  - alertname
                group_wait: 5m
                group_interval: 1h
                repeat_interval: 168h
              # A restore test left suspended (HOM-174): weekly, it can wait.
              - receiver: ntfy-warning
                matchers:
                  - alertname = "CNPGRestoreTestSuspended"
                group_by:
                  - alertname
                group_wait: 5m
                group_interval: 1h
                repeat_interval: 168h
              # End-of-life (HOM-191, _end-of-life.nix): one notification per
              # alert name listing every product; re-sent when the list changes,
              # else daily (critical) or weekly. These fire for weeks or months.
              - receiver: ntfy-critical
                matchers:
                  - alertname =~ "EndOfLife.+"
                  - severity = "critical"
                group_by:
                  - alertname
                group_wait: 5m
                group_interval: 1h
                repeat_interval: 24h
              - receiver: ntfy-warning
                matchers:
                  - alertname =~ "EndOfLife.+"
                group_by:
                  - alertname
                group_wait: 5m
                group_interval: 1h
                repeat_interval: 168h
              - receiver: ntfy-critical
                matchers:
                  - severity = "critical"
                group_wait: 10s
                repeat_interval: 3h
              - receiver: ntfy-warning
                matchers:
                  - severity = "warning"
                  - garage_cluster != ""
                group_wait: 30s
                repeat_interval: 12h
              - receiver: ntfy-warning
                matchers:
                  - severity = "warning"
                  - notify = "phone"
                group_by:
                  - alertname
                group_wait: 30s
                repeat_interval: 12h

          inhibit_rules:
            # HOM-137 N1: mute vmalert-origin alerts (including lease expirations)
            # while the independent prober reports VMSingle or lucius unavailable.
            - source_matchers:
                - alert_source = "prober"
                - alertname =~ "VictoriaMetricsUnavailable|LuciusNotReady"
              target_matchers:
                - alert_source = "vmalert"
            - source_matchers:
                - severity = "critical"
              target_matchers:
                - severity =~ "warning|info"
              equal:
                - namespace
                - alertname
            - source_matchers:
                - severity = "warning"
              target_matchers:
                - severity = "info"
              equal:
                - namespace
                - alertname
            - source_matchers:
                - alertname = "InfoInhibitor"
              target_matchers:
                - severity = "info"
              equal:
                - namespace

          receivers:
            - name: "null"
            - name: heartbeat
              webhook_configs:
                - url_file: /etc/vm/secrets/${heartbeatSecretName}/url
                  send_resolved: false
                  max_alerts: 1
            - ${builtins.toJSON (ntfyReceiver "ntfy-critical" 4 [ "rotating_light" ])}
            - ${builtins.toJSON (ntfyReceiver "ntfy-warning" 3 [ "warning" ])}
        '';
    in
    {
      # Dedicated non-owner read/write Garage key on `garage-backup`, reflected
      # into `observability` as `victoria-metrics-backup-s3-secret-key`.
      garage.keys.victoria-metrics-backup = {
        cluster = "backup";
        owner = false;
        accessKeyId = "GK6ba7b0552fa8e25d30c22c79";
        permissions = {
          read = true;
          write = true;
        };
        secret = {
          inherit namespace;
          application = "victoria-metrics";
          accessKeyIdKey = "AWS_ACCESS_KEY_ID";
          secretAccessKeyKey = "AWS_SECRET_ACCESS_KEY";
        };
      };

      applications.victoria-metrics = {
        imports = [ journalIngest.module ];
        inherit namespace;
        syncPolicy.retry = retry;

        ingresses = {
          victoria-metrics-ui =
            adminIngress "victoria-metrics" "/vmui/" {
              name = "VictoriaMetrics";
              icon = "di:victoriametrics-light";
              description = "Explore metrics and queries";
            }
            // {
              service = "vmsingle-victoria-metrics";
              port = 8429;
              # VMUI serves assets at /vmui and uses /prometheus for its API.
              # Allow its read paths, not ingestion, snapshot, internal or admin.
              paths = [
                { path = "/vmui"; }
                { path = "/prometheus/api/v1/label/"; }
              ]
              ++
                map
                  (path: {
                    path = "/prometheus${path}";
                    pathType = "Exact";
                  })
                  [
                    "/vmui/config.json"
                    "/vmui/custom-dashboards"
                    "/vmui/timezone"
                    "/api/v1/query"
                    "/api/v1/query_range"
                    "/api/v1/series"
                    "/api/v1/labels"
                    "/api/v1/status/tsdb"
                    "/api/v1/status/active_queries"
                    "/api/v1/status/top_queries"
                    "/api/v1/status/metric_names_stats"
                    "/api/v1/export"
                    "/api/v1/export/csv"
                    "/expand-with-exprs"
                    "/prettify-query"
                    "/metric-relabel-debug"
                    "/vmalert/api/v1/rules"
                    "/vmalert/api/v1/alert"
                    "/vmalert/api/v1/rule"
                    "/vmalert/api/v1/group"
                    "/vmalert/api/v1/notifiers"
                  ];
            };
          vmalert-ui =
            adminIngress "vmalert" "/vmalert/" {
              name = "VMAlert";
              icon = "di:victoriametrics-light";
              description = "Inspect alert and recording rules";
            }
            // {
              # Keep this UI available without VMSingle. Glance-k8s also picks
              # just one Ingress per Service, so give each UI its own backend.
              service = "vmalert-victoria-metrics";
              port = 8080;
              path = "/vmalert";
            };
          victoria-logs-ui =
            adminIngress "victoria-logs" "/select/vmui/" {
              name = "VictoriaLogs";
              icon = "di:victoriametrics-light";
              description = "Explore logs";
            }
            // {
              service = vlService;
              port = vlPort;
              # Everything under /select/ is a read (VL v1.55.0 app/vlselect):
              # VMUI and the LogsQL query API. Ingestion (/insert/), deletion
              # (/delete/), /internal/, /metrics and /flags stay unreachable.
              paths = [ { path = "/select/"; } ];
            };
          vmalertmanager-ui =
            adminIngress "vmalertmanager" "/" {
              name = "VMAlertmanager";
              icon = "di:alertmanager";
              description = "Inspect alerts and manage silences";
            }
            // {
              service = "vmalertmanager-victoria-metrics";
              port = 9093;
            };
        };

        yamls = [
          snapshotAuthManifest
          heartbeatManifest
        ];

        resources = {
          # ---- Storage: static node-affined retained local PV on lucius -----
          storageClasses.victoria-local = {
            metadata.labels = partOfLabels;
            provisioner = "kubernetes.io/no-provisioner";
            volumeBindingMode = "WaitForFirstConsumer";
            reclaimPolicy = "Retain";
          };

          # Points at `/mnt/victoria-metrics/data`, which lucius only creates
          # while `scsi1` is mounted (`victoria-metrics-data-dir.service`). If
          # the disk is missing, kubelet fails MountVolume rather than writing
          # to lucius's root disk.
          persistentVolumes.victoria-metrics-data = {
            metadata = {
              labels = partOfLabels // {
                "app.kubernetes.io/name" = "vmsingle";
              };
              annotations."argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
            };
            spec = {
              capacity.storage = "55Gi";
              volumeMode = "Filesystem";
              accessModes = [ "ReadWriteOnce" ];
              persistentVolumeReclaimPolicy = "Retain";
              storageClassName = "victoria-local";
              local.path = "/mnt/victoria-metrics/data";
              nodeAffinity.required.nodeSelectorTerms = [
                {
                  matchExpressions = [
                    {
                      key = "kubernetes.io/hostname";
                      operator = "In";
                      values = [ "lucius" ];
                    }
                  ];
                }
              ];
              claimRef = {
                inherit namespace;
                name = "vmsingle-victoria-metrics";
              };
            };
          };

          # ---- VMSingle (lucius) --------------------------------------------
          vmSingles.victoria-metrics = {
            metadata = {
              inherit namespace;
              labels = partOfLabels;
            };
            spec = {
              # HOM-77 PR 3a: platform (Never); operator v0.76.0 copies
              # spec.priorityClassName into the pod template. Recreate roll;
              # vmagent's emptyDir queue buffers writes meanwhile.
              priorityClassName = "platform";
              retentionPeriod = "30d";
              removePvcAfterDelete = false;
              storage = {
                accessModes = [ "ReadWriteOnce" ];
                storageClassName = "victoria-local";
                volumeName = "victoria-metrics-data";
                resources.requests.storage = "55Gi";
              };
              managedMetadata.labels = partOfLabels;
              useDefaultResources = false;
              useStrictSecurity = true;
              securityContext = luciusStorageSecurityContext;
              nodeSelector = luciusNodeSelector;
              affinity = luciusAffinity;
              tolerations = luciusTolerations;
              resources = {
                # 2026-12-10..28 (HOM-141): p95 1518Mi, p99 1749Mi, max 2011Mi.
                # On 12-28 long subqueries filled the old 2Gi limit and it
                # stopped answering for 6 minutes.
                requests = {
                  cpu = "150m";
                  memory = "1536Mi";
                };
                limits = {
                  cpu = "1000m";
                  memory = "3Gi";
                };
              };
              extraArgs = {
                # Caches size themselves from the limit (default 60 %). 40 % of
                # 3Gi is what they had at 2Gi, so the extra GiB stays free.
                "memory.allowedPercent" = "40";
                # Estimated from a query's output (series x points), not from
                # the samples it reads. A query over it fails with an error.
                # Rules need about 1MiB.
                "search.maxMemoryPerQuery" = "128MiB";
                "storage.minFreeDiskSpaceBytes" = "5GiB";
                loggerFormat = "json";
                snapshotAuthKey = snapshotAuthKeyFile;
                deleteAuthKey = snapshotAuthKeyFile;
                forceFlushAuthKey = snapshotAuthKeyFile;
                forceMergeAuthKey = snapshotAuthKeyFile;
                configAuthKey = snapshotAuthKeyFile;
                flagsAuthKey = snapshotAuthKeyFile;
                pprofAuthKey = snapshotAuthKeyFile;
                "search.resetCacheAuthKey" = snapshotAuthKeyFile;
                "vmalert.proxyURL" = "http://vmalert-victoria-metrics.${namespace}.svc.cluster.local:8080";
              };
              volumes = [
                {
                  name = "snapshot-auth";
                  secret = {
                    secretName = snapshotAuthSecretName;
                    defaultMode = 256; # 0400
                  };
                }
              ];
              volumeMounts = [
                {
                  name = "snapshot-auth";
                  mountPath = "/etc/vm/snapshot-auth";
                  readOnly = true;
                }
              ];
            };
          };

          # ---- VictoriaLogs (HOM-71) ----------------------------------------
          # lucius prepares this directory only while the data disk is mounted.
          persistentVolumes.victoria-logs-data = {
            metadata = {
              labels = partOfLabels // {
                "app.kubernetes.io/name" = "vlsingle";
              };
              annotations."argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
            };
            spec = {
              capacity.storage = "36Gi";
              volumeMode = "Filesystem";
              accessModes = [ "ReadWriteOnce" ];
              persistentVolumeReclaimPolicy = "Retain";
              storageClassName = "victoria-local";
              local.path = "/mnt/victoria-logs/data";
              nodeAffinity.required.nodeSelectorTerms = [
                {
                  matchExpressions = [
                    {
                      key = "kubernetes.io/hostname";
                      operator = "In";
                      values = [ "lucius" ];
                    }
                  ];
                }
              ];
              # The operator gives the PVC the same name as the Service.
              claimRef = {
                inherit namespace;
                name = vlService;
              };
            };
          };

          vlSingles.${vlName} = {
            metadata = {
              inherit namespace;
              labels = partOfLabels;
            };
            spec = {
              image.tag = vlVersion;
              port = toString vlPort;
              # HOM-77 PR 3a: platform (Never). Recreate roll; vlagent and the
              # journal senders buffer and retry meanwhile.
              priorityClassName = "platform";
              retentionPeriod = "30d";
              retentionMaxDiskSpaceUsageBytes = "32GiB";
              removePvcAfterDelete = false;
              storage = {
                accessModes = [ "ReadWriteOnce" ];
                storageClassName = "victoria-local";
                volumeName = "victoria-logs-data";
                resources.requests.storage = "36Gi";
              };
              # The operator copies these labels to its VMServiceScrape.
              managedMetadata.labels = partOfLabels;
              disableAutomountServiceAccountToken = true;
              useDefaultResources = false;
              useStrictSecurity = true;
              securityContext = luciusStorageSecurityContext;
              nodeSelector = luciusNodeSelector;
              affinity = luciusAffinity;
              tolerations = luciusTolerations;
              # 1Gi OOM-looped under the Fluent Bit first-start backfill from 14 hosts
              # (2026-12-14). Fewer concurrent inserts bound ingest memory; senders
              # queue and retry. docs/manual.md "VictoriaLogs".
              # The request follows real use: p99 678Mi (HOM-141, 2026-12-28); the
              # 1022Mi peak was that backfill.
              resources = {
                requests = {
                  cpu = "100m";
                  memory = "704Mi";
                };
                limits.memory = "2Gi";
              };
              logFormat = "json";
              extraArgs = {
                "storage.minFreeDiskSpaceBytes" = "2GiB";
                maxConcurrentInserts = "4";
              };
            };
          };

          vlAgents.${vlName} = {
            metadata = {
              inherit namespace;
              labels = partOfLabels;
            };
            spec = {
              image.tag = vlVersion;
              # HOM-77 PR 3a: platform (Never); DaemonSet rolls one node at a time.
              priorityClassName = "platform";
              k8sCollector = {
                enabled = true;
                # A non-default discovery path prevents the operator from
                # mounting all of /var/log and /var/lib. Kubelet's symlinks
                # here still resolve to the separate /var/log/pods mount.
                logsPath = "/var/log/vlagent-containers";
                includePodLabels = false;
                streamFields = [
                  "kubernetes.pod_namespace"
                  "kubernetes.pod_name"
                  "kubernetes.container_name"
                ];
              };
              tmpDataPath = "/vlagent-data";
              remoteWrite = [
                {
                  url = "${vlURL}/insert/native";
                  maxDiskUsage = "256MiB";
                }
              ];
              volumes = [
                {
                  name = "container-log-links";
                  hostPath = {
                    path = "/var/log/containers";
                    type = "Directory";
                  };
                }
                {
                  name = "pod-logs";
                  hostPath = {
                    path = "/var/log/pods";
                    type = "Directory";
                  };
                }
                {
                  name = "agent-data";
                  emptyDir.sizeLimit = "512Mi";
                }
              ];
              volumeMounts = [
                {
                  name = "container-log-links";
                  mountPath = "/var/log/vlagent-containers";
                  readOnly = true;
                }
                {
                  name = "pod-logs";
                  mountPath = "/var/log/pods";
                  readOnly = true;
                }
                {
                  name = "agent-data";
                  mountPath = "/vlagent-data";
                }
              ];
              tolerations = pve2Pool.tolerations ++ [
                {
                  key = "node-role.kubernetes.io/control-plane";
                  operator = "Exists";
                  effect = "NoSchedule";
                }
              ];
              disableSelfServiceScrape = true;
              useDefaultResources = false;
              useStrictSecurity = true;
              # Read root-owned CRI logs without privilege escalation or write
              # access to the host. Queue and checkpoints live on emptyDir.
              securityContext = {
                runAsUser = 0;
                runAsGroup = 0;
                seccompProfile.type = "RuntimeDefault";
                readOnlyRootFilesystem = true;
                allowPrivilegeEscalation = false;
                capabilities.drop = [ "ALL" ];
              };
              resources = {
                requests = {
                  cpu = "25m";
                  memory = "64Mi";
                };
                limits.memory = "256Mi";
              };
            };
          };

          # ---- VMAgent (prefers lucius, falls back elsewhere) --------------
          vmAgents.victoria-metrics = {
            metadata = {
              inherit namespace;
              labels = partOfLabels;
            };
            spec = {
              replicaCount = 1;
              scrapeInterval = "30s";
              scrapeTimeout = "10s";
              selectAllByDefault = false;
              managedMetadata.labels = partOfLabels;
              serviceScrapeNamespaceSelector = { };
              serviceScrapeSelector.matchLabels = partOfLabels;
              podScrapeNamespaceSelector = { };
              podScrapeSelector.matchLabels = partOfLabels;
              nodeScrapeNamespaceSelector = { };
              nodeScrapeSelector.matchLabels = partOfLabels;
              staticScrapeNamespaceSelector = { };
              staticScrapeSelector.matchLabels = partOfLabels;
              probeNamespaceSelector = { };
              probeSelector.matchLabels = partOfLabels;
              remoteWrite = [
                {
                  url = "http://vmsingle-victoria-metrics.${namespace}.svc.cluster.local:8428/api/v1/write";
                }
              ];
              # Pod-local 2 GiB emptyDir queue capped at 1 GiB per HOM-137.
              remoteWriteSettings = {
                tmpDataPath = "/var/lib/vmagent-remotewrite-data";
                maxDiskUsagePerURL = "1GiB";
              };
              volumes = [
                {
                  name = "remote-write-queue";
                  emptyDir.sizeLimit = "2Gi";
                }
              ];
              volumeMounts = [
                {
                  name = "remote-write-queue";
                  mountPath = "/var/lib/vmagent-remotewrite-data";
                }
              ];
              extraArgs = {
                "promscrape.maxScrapeSize" = "16MiB";
                loggerFormat = "json";
              };
              useDefaultResources = false;
              useStrictSecurity = true;
              tolerations = luciusTolerations;
              affinity = pve2Pool.affinity;
              priorityClassName = "best-effort-apps";
              resources = {
                requests = {
                  cpu = "60m";
                  memory = "320Mi";
                };
                limits = {
                  # 500m throttled 18 % of periods, 67 % in the worst hour (HOM-141).
                  cpu = "1000m";
                  memory = "768Mi";
                };
              };
              configReloaderResources = reloaderResources;
            };
          };

          # ---- VMAlert (luna control-plane) ---------------------------------
          vmAlerts.victoria-metrics = {
            metadata = {
              inherit namespace;
              labels = partOfLabels;
            };
            spec = {
              # HOM-77 PR 3a: platform (Never); alerting stays above the apps
              # it watches under node pressure, without preempting them.
              priorityClassName = "platform";
              replicaCount = 1;
              evaluationInterval = "30s";
              selectAllByDefault = false;
              managedMetadata.labels = partOfLabels;
              ruleNamespaceSelector.matchLabels."kubernetes.io/metadata.name" = namespace;
              ruleSelector.matchLabels = partOfLabels;
              datasource.url = "http://vmsingle-victoria-metrics.${namespace}.svc.cluster.local:8428";
              remoteRead.url = "http://vmsingle-victoria-metrics.${namespace}.svc.cluster.local:8428";
              remoteWrite.url = "http://vmsingle-victoria-metrics.${namespace}.svc.cluster.local:8428";
              notifier.url = "http://vmalertmanager-victoria-metrics.${namespace}.svc.cluster.local:9093";
              # HOM-137 N1: set resendDelay=15m with no maxResolveDuration cap
              # below 60m -> 4 x 15m = 60m lease while true resolves still fire
              # immediately. `alert_source = "vmalert"` is stamped per-alert in
              # `tagAlertRules` (never via externalLabels) so recording rules
              # keep clean label sets.
              extraArgs = {
                "rule.resendDelay" = "15m";
                loggerFormat = "json";
              };
              useDefaultResources = false;
              useStrictSecurity = true;
              affinity = lunaAffinity;
              resources = {
                requests = {
                  cpu = "20m";
                  memory = "64Mi";
                };
                limits = {
                  cpu = "200m";
                  memory = "160Mi";
                };
              };
              configReloaderResources = reloaderResources;
            };
          };

          # ---- Production VMAlertmanager (luna control-plane) ----------------
          vmAlertmanagers.victoria-metrics = {
            metadata = {
              inherit namespace;
              labels = partOfLabels;
            };
            spec = {
              # HOM-77 PR 3a: platform (Never). OnDelete STS: the operator
              # evicts and recreates the pod itself (one at a time).
              priorityClassName = "platform";
              replicaCount = 1;
              selectAllByDefault = false;
              managedMetadata.labels = partOfLabels;
              # Match the legacy ntfy payload implementation.
              image = {
                repository = "quay.io/prometheus/alertmanager";
                tag = "v0.35.1";
              };
              configRawYaml = deliveryConfig;
              secrets = deliverySecrets;
              storage.emptyDir.sizeLimit = "256Mi";
              useDefaultResources = false;
              useStrictSecurity = true;
              affinity = lunaAffinity;
              resources = {
                requests = {
                  cpu = "10m";
                  memory = "64Mi";
                };
                limits = {
                  cpu = "200m";
                  memory = "160Mi";
                };
              };
              configReloaderResources = reloaderResources;
            };
          };

          # ---- NetworkPolicies (HOM-137 N11: direct clients under Calico) ---
          networkPolicies = siteProbes.networkPolicies // {
            vmsingle-victoria-metrics = {
              metadata = {
                inherit namespace;
                labels = partOfLabels;
              };
              spec = {
                podSelector.matchLabels = {
                  "app.kubernetes.io/name" = "vmsingle";
                  "app.kubernetes.io/instance" = "victoria-metrics";
                };
                policyTypes = [ "Ingress" ];
                ingress = [
                  {
                    ports = [
                      {
                        protocol = "TCP";
                        # The pod port: the Service maps 8428 (http-alias) and 8429 to
                        # containerPort 8429, and NetworkPolicy matches the pod port after
                        # DNAT, so 8428 here dropped every write, query and scrape.
                        port = 8429;
                      }
                    ];
                    from = [
                      {
                        podSelector.matchLabels = {
                          "app.kubernetes.io/name" = "vmagent";
                          "app.kubernetes.io/instance" = "victoria-metrics";
                        };
                      }
                      {
                        podSelector.matchLabels = {
                          "app.kubernetes.io/name" = "vmalert";
                          "app.kubernetes.io/instance" = "victoria-metrics";
                        };
                      }
                      {
                        podSelector.matchLabels."app.kubernetes.io/name" = "victoria-metrics-prober";
                      }
                      {
                        podSelector.matchLabels."app.kubernetes.io/name" = "victoria-metrics-backup";
                      }
                      {
                        podSelector.matchLabels."app.kubernetes.io/name" = "grafana";
                      }
                      {
                        namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "glance";
                        podSelector.matchLabels.app = "glance";
                      }
                      traefikPeer
                    ];
                  }
                ];
              };
            };

            ${vlService} = {
              metadata = {
                inherit namespace;
                labels = partOfLabels;
              };
              spec = {
                podSelector.matchLabels = {
                  "app.kubernetes.io/name" = "vlsingle";
                  "app.kubernetes.io/instance" = vlName;
                };
                policyTypes = [ "Ingress" ];
                ingress = [
                  {
                    ports = [
                      {
                        protocol = "TCP";
                        port = vlPort;
                      }
                    ];
                    from = [
                      {
                        podSelector.matchLabels = {
                          "app.kubernetes.io/name" = "vlagent";
                          "app.kubernetes.io/instance" = vlName;
                        };
                      }
                      { podSelector = vmPodSelector "vmagent"; }
                      { inherit (journalIngest) podSelector; }
                      {
                        podSelector.matchLabels."app.kubernetes.io/name" = "victoria-metrics-prober";
                      }
                      # The Grafana datasource (apps/augur/grafana/victorialogs.nix)
                      # and the VMUI ingress (read paths only, Pocket ID admin).
                      {
                        podSelector.matchLabels."app.kubernetes.io/name" = "grafana";
                      }
                      traefikPeer
                    ];
                  }
                ];
              };
            };

            vmalert-victoria-metrics = {
              metadata = {
                inherit namespace;
                labels = partOfLabels;
              };
              spec = {
                podSelector = vmPodSelector "vmalert";
                policyTypes = [ "Ingress" ];
                ingress = [
                  {
                    ports = [
                      {
                        protocol = "TCP";
                        port = 8080;
                      }
                    ];
                    from = [
                      traefikPeer
                      # Keeps VMSingle's rule/alert proxy and VMUI Alerts working.
                      { podSelector = vmPodSelector "vmsingle"; }
                    ];
                  }
                  {
                    # Preserve both VMAgent scrape endpoints.
                    ports =
                      map
                        (port: {
                          inherit port;
                          protocol = "TCP";
                        })
                        [
                          8080
                          8435
                        ];
                    from = [ { podSelector = vmPodSelector "vmagent"; } ];
                  }
                ];
              };
            };

            vmalertmanager-victoria-metrics = {
              metadata = {
                inherit namespace;
                labels = partOfLabels;
              };
              spec = {
                podSelector.matchLabels = {
                  "app.kubernetes.io/name" = "vmalertmanager";
                  "app.kubernetes.io/instance" = "victoria-metrics";
                };
                policyTypes = [ "Ingress" ];
                ingress = [
                  {
                    ports = [
                      {
                        protocol = "TCP";
                        port = 9093;
                      }
                    ];
                    from = [
                      {
                        podSelector.matchLabels = {
                          "app.kubernetes.io/name" = "vmalert";
                          "app.kubernetes.io/instance" = "victoria-metrics";
                        };
                      }
                      {
                        podSelector.matchLabels."app.kubernetes.io/name" = "victoria-metrics-prober";
                      }
                      {
                        podSelector.matchLabels."app.kubernetes.io/name" = "grafana";
                      }
                      {
                        namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "glance";
                        podSelector.matchLabels.app = "glance";
                      }
                      traefikPeer
                    ];
                  }
                  {
                    # The reloader is scraped on its pod port; keep it private
                    # to VMAgent while the other clients use Alertmanager's API.
                    ports = [
                      {
                        protocol = "TCP";
                        port = 9093;
                      }
                      {
                        protocol = "TCP";
                        port = 8435;
                      }
                    ];
                    from = [
                      {
                        podSelector.matchLabels = {
                          "app.kubernetes.io/name" = "vmagent";
                          "app.kubernetes.io/instance" = "victoria-metrics";
                        };
                      }
                    ];
                  }
                ];
              };
            };
          };

          # ---- RBAC for garage-operator HTTPS metrics scrape ----------------
          clusterRoleBindings = prober.clusterRoleBindings // {
            garage-operator-metrics-reader-vmagent = {
              metadata.labels = partOfLabels;
              roleRef = {
                apiGroup = "rbac.authorization.k8s.io";
                kind = "ClusterRole";
                name = "garage-operator-metrics-reader";
              };
              subjects = [
                {
                  kind = "ServiceAccount";
                  name = "vmagent-victoria-metrics";
                  inherit namespace;
                }
              ];
            };
          };

          inherit (prober)
            serviceAccounts
            clusterRoles
            ;
          services = prober.services // siteProbes.services;
          deployments = prober.deployments // siteProbes.deployments;
          configMaps = prober.configMaps // backup.configMaps // siteProbes.configMaps;
          inherit (siteProbes) vmProbes;
          inherit (backup) cronJobs;
          inherit (scrapes)
            vmNodeScrapes
            vmServiceScrapes
            vmPodScrapes
            vmStaticScrapes
            ;
          vmRules = tagAlertRules (removeAttrs upstreamRules [ "cnpg" ] // runbooks.annotate ownRules);
        };
      };
    };
}
