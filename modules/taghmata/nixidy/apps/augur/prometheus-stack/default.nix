{ self, ... }: {
  nixidy.envs.prod.apps.prometheus-stack =
    {
      config,
      charts,
      lib,
      vars,
      ...
    }:
    let
      namespace = "observability";
      domain = config.noosphere.domain;

      # Clan var outputs that exist only once the vars have been generated:
      #   vars/shared/ntfy-access/alertmanager-ntfy/value            (reliquary/ntfy)
      #   vars/shared/alertmanager-heartbeat/alertmanager-heartbeat/value (reliquary/alertmanager)
      # Read them when present, render without them when absent, so the flake evaluates
      # either way and an unconfigured receiver can never reference a file that is not
      # mounted (Alertmanager rejects the whole config file for one unreadable path,
      # which would take every alert down, not just the missing one).
      ntfySecretName = "alertmanager-ntfy";
      heartbeatSecretName = "alertmanager-heartbeat";
      ntfySecretYaml = vars.shared "ntfy-access" "alertmanager-ntfy";
      heartbeatSecretYaml = vars.shared "alertmanager-heartbeat" "alertmanager-heartbeat";
      ntfyReady = builtins.pathExists ntfySecretYaml;
      heartbeatReady = builtins.pathExists heartbeatSecretYaml;

      secretMount = name: "/etc/alertmanager/secrets/${name}";

      ntfyReceiver = import ../_ntfy-receiver.nix {
        inherit lib vars;
        credentialsFile = "${secretMount ntfySecretName}/token";
      };
    in
    {
      applications.prometheus-crds = {
        inherit namespace;

        # The operator's CRDs are too large for client-side apply: ArgoCD would
        # store each whole object in its last-applied-configuration annotation,
        # and the API server rejects annotations over 262144 bytes ("Too long").
        # Server-side apply keeps no such annotation.
        syncPolicy.syncOptions.serverSideApply = true;

        helm.releases.prometheus-operator-crds = {
          chart = charts.prometheus-community.prometheus-operator-crds;
        };
      };

      applications.prometheus-grafana = {
        inherit namespace;
        createNamespace = true;
        # Sync this app explicitly after VMAlertmanager delivery and Healthchecks
        # pass. Independent Argo apps do not share resource sync-wave ordering.
        syncPolicy.autoSync.enable = false;

        helm.releases.kube-prometheus-stack = {
          chart = charts.prometheus-community.kube-prometheus-stack;
          includeCRDs = false;

          values = {
            crds.enabled = true;
            fullnameOverride = "prometheus";

            # Storage. `storageSpec: {}` today means the operator falls back to an
            # emptyDir named prometheus-prometheus-prometheus-db: the 30d retention
            # below would then delete nothing, because a pod restart wipes the TSDB.
            # (Observed: retention=10d, but the oldest queryable sample was the pod's
            # own start time, 3d15h back.)
            #
            # storageClassName = longhorn, because that is what every other
            # stateful-but-unpinned workload here uses (harbor, forgejo, the *arr
            # stack, vikunja, karakeep, bytestash), and Prometheus is one of
            # them: replicas=1 with only a *preferred* anti-affinity, so the pod can
            # land on any node and the volume has to follow it over the network.
            # local-path is what Garage's own pods use, and for a reason that does
            # not apply here: those are pinned one-per-machine by required
            # anti-affinity, Garage replicates its own data, and the operator owns
            # those claims. local-path is node-bound (WaitForFirstConsumer, Retain) so
            # a Prometheus pod rescheduled onto another node could not bind its old
            # volume -- which is exactly the failure mode the new volume is meant to
            # remove -- and it has allowVolumeExpansion=false, so a 30-day TSDB could
            # never grow. Longhorn gives Retain, 2 replicas (numberOfReplicas=2 /
            # persistence.defaultClassReplicaCount=2), expansion, and it is the one
            # storage class with a backup target (NFS on the NAS) and snapshot
            # RecurringJobs already defined. CNPG's longhorn-cnpg-strict-local is the
            # wrong shape: it is dataLocality=strict-local for latency-sensitive
            # random IO, and a TSDB is sequential appends + compaction.
            # Cost: 2 replicas x 50Gi = 100Gi of the 590Gi-per-node schedulable
            # Longhorn pool, on nodes with ~1.6TB free on /var/lib/longhorn.
            #
            # Size is set from the measured rate, not a guess. Before the change:
            # prometheus_tsdb_head_series = 282810,
            # rate(prometheus_tsdb_head_samples_appended_total[15m]) = 10362 samples/s,
            # sum(prometheus_tsdb_storage_blocks_bytes) = 4.46GB for 3d15h of data
            # => 1.31 GB/day => 1.37 bytes per sample. Adding Garage is 6 targets x
            # ~3.3-3.5k samples per scrape at 30s = ~680 samples/s (+6.6%), so
            # ~11.0k samples/s => 1.41 GB/day => 30d ~= 42GB, plus the WAL.
            # 50Gi leaves ~19% headroom; retentionSize 45GB is the guard rail: it is
            # above the 30d figure, so time-based retention decides when data goes
            # away, and a cardinality spike evicts old data instead of filling the
            # volume and crash-looping Prometheus.
            prometheus.prometheusSpec = {
              retention = "30d";
              retentionSize = "45GB";

              # BestEffort before HOM-52; the data needed to debug a starved node
              # comes from here. 14 days: CPU p95 0.12, max 0.33; working set p95
              # 1947Mi, max 2693Mi. No limits: an OOM kill loses the WAL replay
              # time and the scrapes in between.
              resources.requests = {
                cpu = "150m";
                memory = "2Gi";
              };

              storageSpec.volumeClaimTemplate.spec = {
                accessModes = [ "ReadWriteOnce" ];
                storageClassName = "longhorn";
                resources.requests.storage = "50Gi";
              };

              # Not load-bearing today: the API server already defaults a
              # StatefulSet to Retain/Retain. Declared because switching from
              # emptyDir to a volumeClaimTemplate changes an immutable field, and the
              # operator may have to delete and recreate the StatefulSet to do it.
              # That is also the restart this change causes.
              persistentVolumeClaimRetentionPolicy = {
                whenDeleted = "Retain";
                whenScaled = "Retain";
              };

              # Probes. The operator's defaults are liveness 3s/5s/6 (a 30 s budget) and
              # readiness 3s/5s/3. On 2026-12-01 that killed the pod 9 times in ~25 h on
              # luna (IO PSI 58-89 %). Each time it was a liveness `/-/healthy: context
              # deadline exceeded` during head compaction, then a 2.5-4 min WAL replay.
              # The killed compaction never persisted the head, so the WAL grew and each
              # replay got longer. 15s x 10 = 150 s rides out a stall like that.
              # /-/healthy only stops answering when the process gets no CPU or IO, and
              # an OOM kill does not go through this probe at all.
              #
              # The operator merges this entry into its generated `prometheus` container
              # by name (strategic merge). httpGet is spelled out to match what the
              # operator generates, so the probe keeps its handler even if a future
              # operator replaces the probe instead of merging it field by field.
              # The port is `http-web`, the chart's prometheusSpec.portName, NOT the
              # operator's usual `web`. A probe merged with a port name the container
              # does not have fails every time: an endless kill loop.
              #
              # 150 s is a safety net, not the fix. One killed cycle on luna spent
              # 28.5 min in a single 2 h block compaction without finishing. Moving
              # the pod to sol (below) is the actual fix.
              containers = [
                {
                  name = "prometheus";
                  livenessProbe = {
                    httpGet = {
                      path = "/-/healthy";
                      port = "http-web";
                      scheme = "HTTP";
                    };
                    timeoutSeconds = 10;
                    periodSeconds = 15;
                    failureThreshold = 10;
                  };
                  readinessProbe = {
                    httpGet = {
                      path = "/-/ready";
                      port = "http-web";
                      scheme = "HTTP";
                    };
                    timeoutSeconds = 10;
                    periodSeconds = 15;
                    failureThreshold = 3;
                  };
                }
              ];

              # Startup budget 30 min instead of the operator's 15. While the loop
              # runs, every head compaction is killed, so the WAL keeps growing: 17
              # segments at ~10 s each on luna on 2026-12-01, up to maxSegment=1411 by
              # 19:37. A startup-probe failure in the middle of a replay restarts the
              # container and the replay starts over.
              maximumStartupDurationSeconds = 1800;

              # Placement: prefer sol, and only sol. The Longhorn volume's replicas
              # are on sol and terra (dataLocality disabled). On luna, every TSDB read
              # and compaction went through luna's engine over the storage network
              # while luna was the most IO-starved node: 58-89 % IO PSI against sol's
              # 2-3 % (2026-12-01).
              #
              # There is deliberately no second choice. terra had the least free
              # memory at review time (1.25 GiB available, 117 % of allocatable), so
              # ranking it above luna would steer a 2-3.5 GiB working set onto the
              # tightest node whenever sol is down. When sol can't take the pod, the
              # scheduler's own resource scoring picks between luna and terra. mars is
              # excluded by its control-plane NoSchedule taint.
              #
              # Preferred, not required: every worker runs CI slots, and the pod must
              # still schedule while sol is rebooting or drained. It does NOT move back
              # by itself (IgnoredDuringExecution): after a sol reboot or drain, check
              # the pod's NODE and delete the pod if it isn't on sol.
              #
              # nodeAffinity only: the chart appends its own (soft) podAntiAffinity
              # under this same `affinity:` key, so a podAntiAffinity here would render
              # a duplicate YAML key.
              affinity.nodeAffinity.preferredDuringSchedulingIgnoredDuringExecution = [
                {
                  weight = 100;
                  preference.matchExpressions = [
                    {
                      key = "kubernetes.io/hostname";
                      operator = "In";
                      values = [ "sol" ];
                    }
                  ];
                }
              ];
            };

            # --- Alertmanager: routes, receivers, storage ---------------------------
            #
            # This file used to configure `alertManager` (capital M). The chart's values
            # key is `alertmanager`, so that block never reached the chart: fullNameOverride
            # and ingress.enabled were inert, and Alertmanager has been running the chart's
            # default config -- one `null` receiver, i.e. every alert, the Garage ones
            # included, went nowhere. The block is now spelled correctly.
            #
            # fullNameOverride is deliberately NOT re-applied: making it take effect would
            # rename the StatefulSet (prometheus-alertmanager -> alertmanager-alertmanager),
            # orphan the running one and its state for no gain. ingress.enabled stays at the
            # chart default (false).
            alertmanager = {
              enabled = true;

              # Helm merges these maps into the chart default, so global/inhibit_rules/
              # templates stay as they are; `routes` and `receivers` are lists and are
              # replaced whole, which is why the null receiver is re-declared below.
              config = {
                route.routes =
                  lib.optionals heartbeatReady [
                    {
                      # Watchdog is expr: vector(1) with severity: none -- it fires on
                      # every evaluation, and it is the only alert whose *absence* is the
                      # signal. Silence here means Prometheus, Alertmanager, the cluster,
                      # the network or the lab's power are down together, and this route is
                      # the one thing that notices, because the check lives outside the
                      # pipeline it is watching.
                      #
                      # The healthchecks.io check expects a ping every 1m and alerts
                      # after 5m of grace, so Alertmanager re-sends Watchdog every
                      # minute: a notification goes out when both group_interval and
                      # repeat_interval have elapsed, hence both at 1m. Five missed
                      # pings before anyone is told.
                      #
                      # No send_resolved here: that is a receiver field (set below),
                      # and an unknown field in a route makes Alertmanager reject the
                      # whole config.
                      receiver = "heartbeat";
                      matchers = [ ''alertname = "Watchdog"'' ];
                      group_by = [ "alertname" ];
                      group_wait = "0s";
                      group_interval = "1m";
                      repeat_interval = "1m";
                    }
                  ]
                  ++ lib.optionals ntfyReady [
                    {
                      receiver = "ntfy-critical";
                      matchers = [ ''severity = "critical"'' ];
                      group_wait = "10s";
                      repeat_interval = "3h";
                    }
                    {
                      # Warnings are the noisy half -- 97 of the rules loaded in this
                      # cluster are severity=warning, and paging a phone for
                      # KubeletPlegDurationHigh or TargetDown on a homelab is how people
                      # start ignoring the phone. Garage is the thing this whole branch was
                      # built to watch, and its rules are the only ones whose alerts carry
                      # a garage_cluster label (stamped by the ServiceMonitor relabel, then
                      # kept by every rule's `by (garage_cluster)` / `and` expression).
                      # So that label is the discriminator: Garage warnings page, everything
                      # else falls out of `routes` to the parent receiver, which is "null".
                      receiver = "ntfy-warning";
                      matchers = [
                        ''severity = "warning"''
                        ''garage_cluster != ""''
                      ];
                      group_wait = "30s";
                      repeat_interval = "12h";
                    }
                    {
                      # The general version of the rule above, and the reason the Garage
                      # route can stay exactly as it is: a warning pages when the rule that
                      # produced it says so, instead of when it happens to carry a label
                      # that belongs to a different subsystem. `notify: phone` is stamped by
                      # the cerberus rules in ./cerberus-alerts.nix (their pageLabels).
                      #
                      # Nothing else in this cluster carries the label today, so a warning
                      # that is neither Garage nor cerberus (KubeletPlegDurationHigh,
                      # TargetDown on a cluster job, KubeVersionMismatch, ...) still falls
                      # out of `routes` to the parent receiver, which is "null" — the
                      # behaviour that keeps 97 cluster warnings off the phone is unchanged.
                      #
                      # group_by is deliberately narrower than the inherited [namespace]:
                      # every cerberus series has namespace="" (it is not a pod), so with
                      # the inherited grouping all of cerberus' warnings would land in one
                      # group whose title renders empty and whose re-notification timer is
                      # shared. Grouping by alertname gives each rule its own group, which
                      # is also what makes the ntfy `title` (rendered from
                      # .CommonLabels.alertname) mean something.
                      receiver = "ntfy-warning";
                      matchers = [
                        ''severity = "warning"''
                        ''notify = "phone"''
                      ];
                      group_by = [ "alertname" ];
                      group_wait = "30s";
                      repeat_interval = "12h";
                    }
                  ];

                receivers = [
                  { name = "null"; }
                ]
                ++ lib.optionals heartbeatReady [
                  {
                    name = "heartbeat";
                    webhook_configs = [
                      {
                        # The ping URL is a credential: anyone holding it can mark the
                        # check healthy. It lives in the var-rendered Secret the operator
                        # mounts, and Alertmanager reads the URL from the file.
                        url_file = "${secretMount heartbeatSecretName}/url";
                        send_resolved = false;
                        max_alerts = 1;
                      }
                    ];
                  }
                ]
                ++ lib.optionals ntfyReady [
                  (ntfyReceiver "ntfy-critical" 4 [ "rotating_light" ])
                  (ntfyReceiver "ntfy-warning" 3 [ "warning" ])
                ];
              };

              alertmanagerSpec = {
                # Stops both legacy ntfy and Watchdog delivery without changing
                # the rendered config Secret or dropping the retained PVC.
                replicas = 0;

                # Silences, inhibition state and the Alertmanager WAL live in the pod's
                # emptyDir today: restart the pod and every silence you set to keep a
                # known-bad node quiet disappears, along with the inhibition state, and
                # the group timers reset -- which is how a re-notified alert after a
                # restart looks identical to a new one. 2Gi is oversized for what
                # Alertmanager actually keeps (silences + a small bucket WAL); it is the
                # smallest size that leaves room for a burst of alert groups, and at
                # Longhorn's 2 replicas that is 4Gi of the ~590Gi schedulable pool.
                # Same storage class as Prometheus above, for the same reason: replicas=1
                # with a *preferred* anti-affinity, so the pod can move nodes and the
                # volume has to follow it.
                #
                # Adding volumeClaimTemplates is an immutable change: the operator has to
                # recreate the StatefulSet, so this change costs one Alertmanager restart,
                # and the state in the emptyDir is lost exactly once, on the way onto the
                # volume. From here on it survives restarts.
                storage.volumeClaimTemplate.spec = {
                  accessModes = [ "ReadWriteOnce" ];
                  storageClassName = "longhorn";
                  resources.requests.storage = "2Gi";
                };

                persistentVolumeClaimRetentionPolicy = {
                  whenDeleted = "Retain";
                  whenScaled = "Retain";
                };

                # The operator mounts each of these into the alertmanager container at
                # /etc/alertmanager/secrets/<name>/, which is where url_file and
                # credentials_file above point. Declaring a secret that does not exist
                # would leave the pod unschedulable, hence the guards.
                secrets =
                  lib.optionals ntfyReady [ ntfySecretName ] ++ lib.optionals heartbeatReady [ heartbeatSecretName ];
              };
            };

            grafana = {
              enabled = true;
              fullnameOverride = "grafana";
              forceDeployDatasources = false;
              forceDeployDashboards = false;
              defaultDashboardsEnabled = true;
              serviceMonitor.enabled = true;
              # Keep the existing provisioned UIDs and all dashboard references.
              sidecar.datasources = {
                url = "http://vmsingle-victoria-metrics.observability.svc:8428";
                alertmanager.url = "http://vmalertmanager-victoria-metrics.observability.svc:9093";
              };
              admin = {
                existingSecret = "grafana-admin-secret";
                userKey = "admin-user";
                passwordKey = "admin-password";
              };
            };

            kubeApiServer = {
              enabled = true;

              # job=apiserver was 198 845 of 353 186 head series (56 %) on 2026-12-01.
              # Four apiservers each expose every histogram. The third rule drops seven
              # whole `_bucket` families (~114.7 k series, 32 %). No default
              # PrometheusRule and no provisioned Grafana dashboard uses them (checked
              # in the rendered manifests and live, across observability, cnpg-system
              # and garage-operator). Their `_sum`/`_count` stay.
              #   apiserver_request_duration_seconds_bucket       29 150  (rules use the _sli_ variant)
              #   etcd_request_duration_seconds_bucket            22 390  (kubeEtcd is off)
              #   apiserver_request_body_size_bytes_bucket        15 904
              #   apiserver_watch_list_duration_seconds_bucket    13 572
              #   apiserver_watch_cache_read_wait_seconds_bucket  13 048
              #   apiserver_response_sizes_bucket                 12 368
              #   apiserver_watch_events_sizes_bucket              8 289
              # apiserver_request_sli_duration_seconds_bucket (~15 k) is KEPT: it feeds
              # the kube-apiserver availability/burnrate/histogram rules, hence
              # KubeAPIErrorBudgetBurn and the "API server" dashboard.
              #
              # The first two rules are the chart's own defaults (kube-prometheus-stack
              # 94.2.2 values.yaml), copied verbatim. Helm replaces lists instead of
              # merging them, so setting this key without them would drop the chart's
              # le-thinning and bring those buckets back. Re-check them on chart bumps.
              serviceMonitor.metricRelabelings = [
                {
                  action = "drop";
                  regex = ''(etcd_request|apiserver_request_slo|apiserver_request_sli|apiserver_request)_duration_seconds_bucket;(0\.15|0\.2|0\.3|0\.35|0\.4|0\.45|0\.6|0\.7|0\.8|0\.9|1\.25|1\.5|1\.75|2|3|3\.5|4|4\.5|6|7|8|9|15|20|40|45|50)(\.0)?'';
                  sourceLabels = [
                    "__name__"
                    "le"
                  ];
                }
                {
                  action = "drop";
                  regex = ''apiserver_watch_events_dispatch_duration_seconds_bucket;(0\.0005|0\.005|0\.025|0\.05|0\.25|0\.5|2\.5)'';
                  sourceLabels = [
                    "__name__"
                    "le"
                  ];
                }
                {
                  action = "drop";
                  regex = lib.concatStringsSep "|" [
                    "apiserver_request_duration_seconds_bucket"
                    "etcd_request_duration_seconds_bucket"
                    "apiserver_request_body_size_bytes_bucket"
                    "apiserver_watch_list_duration_seconds_bucket"
                    "apiserver_watch_cache_read_wait_seconds_bucket"
                    "apiserver_response_sizes_bucket"
                    "apiserver_watch_events_sizes_bucket"
                  ];
                  sourceLabels = [ "__name__" ];
                }
              ];
            };
            kubelet = {
              enabled = true;
              serviceMonitor = {
                metricRelabelings = [
                  {
                    action = "replace";
                    sourceLabels = [ "node" ];
                    targetLabel = "instance";
                  }
                ];
              };
            };

            # Disable control plane component monitoring for RKE2
            # These create Endpoint resources that ArgoCD excludes
            kubeControllerManager.enabled = false;
            kubeEtcd.enabled = false;
            kubeScheduler.enabled = false;
            kubeProxy.enabled = false;

            # CoreDNS works fine
            coredDns.enabled = true;

            kube-state-metrics = {
              fullnameOverride = "kube-state-metrics";

              # Metrics from custom resources' status, for the Glance Homelab
              # page. Longhorn exports backups only per Backup CR; its
              # BackupVolume (one per volume ever backed up, including deleted
              # ones) carries the newest backup's time. KSM parses the RFC3339
              # string into a unix timestamp (tested with v2.20.0, 2026-12-02).
              # The chart grants list/watch through rbac.extraRules.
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

            # ingress = {
            #   enabled = true;
            #   ingressClassName = "traefik";
            #   hosts =
            # };
          };
        };

        yamls = [
          ''
            apiVersion: isindir.github.com/v1alpha3
            kind: SopsSecret
            metadata:
                name: grafana-admin-secret
                namespace: observability
            spec:
                secretTemplates:
                    - name: ENC[AES256_GCM,data:amEb//H1Kn2FPTYqaAhs1EewacQ=,iv:zGAYTF2HzAlv42/uRtg6/7KZuUqQ9HtoIGPqzobhN+w=,tag:1eSzFs6RfwE9XysFtD7EAA==,type:str]
                      type: ENC[AES256_GCM,data:LQlnKDfr,iv:I1UOzWuPBgvPpcw5SbzPIOE0dNZ4O7XETT4M5lRFT5A=,tag:CBZ+agxOEP//+6C8nZZiDg==,type:str]
                      stringData:
                        admin-user: ENC[AES256_GCM,data:UibhMLk=,iv:QKDw+uO/a8rgWBBwq3DNY399xq9FQr3sgJd8Trv5y7k=,tag:Ak9yBkYCWUOAH5suf+yAhQ==,type:str]
                        admin-password: ENC[AES256_GCM,data:oGwQ3JrQoqP+NIEeZVI/6fHb3i0=,iv:/WGvXG0LBXNwoP8/8eyKNI+obOnDpGJt0QZ5m577PRU=,tag:lipFbA/X720FgmodC204RA==,type:str]
            sops:
                age:
                    - recipient: age1juzhlapy63msgtzzelusuqqq0hy24907eh0zd7xxzpkjtt5m053sv6a38g
                      enc: |
                        -----BEGIN AGE ENCRYPTED FILE-----
                        YWdlLWVuY3J5cHRpb24ub3JnL3YxCi0+IFgyNTUxOSBOdGdsMWNSemlyTFRtNTNE
                        ZUw1bGd0MEJ4dDlxS1prVmpkN3E0N2dBZ1ZBCnRDamlmT2JhSUp0WktYUkxGSWY5
                        dkxPanVvRU43THVNampUeUlwQldUWjQKLS0tIHRPUnpvQytOZGQzZGpHMldDK0Rp
                        dFZpV3RZbkZQcUtXU051ZjNpa0lTR2MKUhU7LqwAuv99A1xJGp6/aOtlZf0MpIRU
                        bA9endhStVa5/YO332flqYqeP6HP641LPHN3Xm+4PEzHFUqoB2kgjQ==
                        -----END AGE ENCRYPTED FILE-----
                lastmodified: "2025-12-28T12:36:50Z"
                mac: ENC[AES256_GCM,data:XH5yaKVWDiNTuH7Ox6/XoRkixRWwjK+Ubj5Yva69SeXhQiMzloBK8f9dXMufq40F3WrPSt3GZuFusk/3rWI6TqPUebzy7XwYQUBjRwpjaWmohPgpVikC9AFXAvpWqGU5Gixyq6yfhd664Fd1UqXrHYsCWNDKv9uMYlN++nuJx1Y=,iv:wiGRggc4A7L12qkp2n+CA5up7hn9GUsR6C4FTz9Zvsg=,tag:VNuNEMPB21n/4dTcw+B9lg==,type:str]
                encrypted_suffix: Templates
                version: 3.11.0
          ''
        ]
        # Cluster-side credentials for the Alertmanager receivers, generated by
        # reliquary/ntfy and reliquary/alertmanager and read straight out of the var
        # store, exactly like garage-operator reads its rpc/admin SopsSecrets. They are
        # sops-encrypted manifests: the plaintext token and ping URL never appear in a
        # rendered manifest, only in the Secret the sops-secrets-operator produces from
        # them in observability.
        #
        # Guarded because they do not exist until the vars are generated
        #   clan vars generate cerberus --generator ntfy-access
        #   clan vars generate cerberus --generator alertmanager-heartbeat
        # and the flake must evaluate before then (see the let block).
        ++ lib.optionals ntfyReady [ (builtins.readFile ntfySecretYaml) ]
        ++ lib.optionals heartbeatReady [ (builtins.readFile heartbeatSecretYaml) ];

        ingresses.grafana-ip-root = {
          namespace = "observability";
          host = "grafana.${domain}";
          service = "grafana";
          port = 80;
          tlsSecret = "grafana-tls";
          glance = {
            name = "Grafana";
            icon = "di:grafana";
            description = "Dashboards";
            id = "grafana";
            parent = "grafana";
            category = "observability";
          };
        };
      };
    };

  perSystem = { system, ... }: {
    nixidy.crds.definitions = {
      kube-prometheus-stack.chart =
        self.inputs.nixhelm.chartsDerivations.${system}.prometheus-community.kube-prometheus-stack;
      prometheus.chart = self.inputs.nixhelm.chartsDerivations.${system}.prometheus-community.prometheus;
    };
  };
}
