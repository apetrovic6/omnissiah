{ self, ... }: {
  nixidy.envs.prod.apps.cloudnative-pg =
    {
      charts,
      config,
      pkgs,
      ...
    }:
    {
      applications.barman-cloud = {
        namespace = "cnpg-system";

        helm.releases.barman-cloud = {
          chart = charts.cloudnative-pg.plugin-barman-cloud;
          values = {
            priorityClassName = "platform-critical"; # HOM-77

            # No requests before HOM-141: scoring counted the plugin as
            # 100m/200Mi. KRR 2026-12-13 (78 h of VictoriaMetrics, memory =
            # max + 15 %, CPU = p95): 77Mi / 5m -> 96Mi / 5m. No limits: it
            # serves every CNPG WAL archive/backup call; an OOM kill breaks
            # archiving. Runs on luna today.
            resources.requests = {
              cpu = "5m";
              memory = "96Mi";
            };
          };
        };
      };

      applications.cloudnativepg =
        let
          namespace = "cnpg-system";
        in
        {
          inherit namespace;
          createNamespace = true;
          # Two CNPG CRDs and the cnpg-grafana-dashboard ConfigMap are over the
          # 256 KiB last-applied-configuration limit of client-side apply, so every
          # sync failed on them (since 2026-10-07). Server-side apply keeps no such
          # annotation. Same fix as the garage-operator app.
          syncPolicy.syncOptions.serverSideApply = true;

          helm.releases.cloudnative-pg = {
            chart = charts.cloudnative-pg.cloudnative-pg;

            values = {
              # One operator per worker (luna, terra, sol; mars is a tainted
              # control plane and takes none). Every Postgres failover needs a
              # running operator: the leader decides it. With one replica on
              # each worker, losing any node leaves two, one of which takes
              # the lease at once. On 2026-12-01 two of the three pods sat on
              # luna, so the hostname anti-affinity is required, not
              # preferred. HA decision 2026-12-02.
              #
              # Three replicas on three schedulable nodes leave no free node
              # for a surge pod, so a rolling update replaces one pod at a
              # time instead (maxSurge 0, maxUnavailable 1): two operators
              # stay up throughout. With a worker down the third pod stays
              # Pending until it is back; the other two keep working.
              replicaCount = 3;
              priorityClassName = "platform-critical"; # HOM-77
              updateStrategy = {
                type = "RollingUpdate";
                rollingUpdate = {
                  maxSurge = 0;
                  maxUnavailable = 1;
                };
              };
              affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
                {
                  topologyKey = "kubernetes.io/hostname";
                  labelSelector.matchLabels = {
                    "app.kubernetes.io/name" = "cloudnative-pg";
                    "app.kubernetes.io/instance" = "cloudnative-pg";
                  };
                }
              ];

              # BestEffort before HOM-52. The leader runs the instance status
              # checks that decide failovers; starved, it reports healthy
              # instances as unreachable. 14 days: leader CPU p95 0.094,
              # standbys <= 0.017; working set p99 98Mi (HOM-141). The
              # request is per replica and the leader moves, so 50m for all
              # three. No limits.
              resources.requests = {
                cpu = "50m";
                memory = "112Mi";
              };

              monitoring = {
                podMonitorEnabled = false;
                # Enable Grafana dashboard ConfigMap
                grafanaDashboard = {
                  create = true;
                  configMapName = "cnpg-grafana-dashboard";
                  labels = {
                    # Label for Grafana sidecar to auto-discover the dashboard
                    grafana_dashboard = "1";
                  };
                };
              };

              # Keep the existing inheritance contract across CNPG upgrades.
              config = {
                data = {
                  # Preserve resource labels without rolling the operator.
                  INHERITED_LABELS = "release";
                  WATCH_NAMESPACE = "";
                  # An operator upgrade that changes the instance pod spec rolls every
                  # cluster; start them 3 min apart instead of all at once (CNPG 1.31,
                  # #344), so one node's pinned instances never restart together.
                  CLUSTERS_ROLLOUT_DELAY = "180";
                };
              };
            };
          };

          # The chart has no PDB template; protect the 3-replica operator during
          # voluntary disruptions (e.g. node drains).
          resources.podDisruptionBudgets.cloudnative-pg = {
            spec = {
              maxUnavailable = 1;
              selector.matchLabels = {
                "app.kubernetes.io/name" = "cloudnative-pg";
                "app.kubernetes.io/instance" = "cloudnative-pg";
              };
            };
          };

          # HOM-136: CNPG Backup CRs are records only — the data in Garage is
          # pruned by the ObjectStore retentionPolicy — but nothing ever
          # garbage-collected the CRs themselves. This daily job deletes the
          # ones older than 35 days, keeping the newest 7 completed per
          # cluster and never touching running/started/pending ones.
          #
          # The pruner is a stdlib-only Go binary (services/cnpg-backup-pruner)
          # in a one-binary image on Zot (homelab/cnpg-backup-pruner,
          # anonymous-read). It replaced a bash+jq script on bitnamilegacy/kubectl
          # (23 Critical / 94 High in Trivy, 2026-12-15); on the live Backup list
          # both select the same objects. `-dry-run` prints without deleting.
          resources.serviceAccounts.cnpg-backup-pruner = { };

          resources.clusterRoles.cnpg-backup-pruner = {
            rules = [
              {
                apiGroups = [ "postgresql.cnpg.io" ];
                resources = [ "backups" ];
                verbs = [
                  "get"
                  "list"
                  "delete"
                ];
              }
            ];
          };

          resources.clusterRoleBindings.cnpg-backup-pruner = {
            roleRef = {
              apiGroup = "rbac.authorization.k8s.io";
              kind = "ClusterRole";
              name = "cnpg-backup-pruner";
            };
            subjects = [
              {
                kind = "ServiceAccount";
                name = "cnpg-backup-pruner";
                inherit namespace;
              }
            ];
          };

          resources.cronJobs.cnpg-backup-pruner = {
            spec = {
              schedule = "23 4 * * *";
              concurrencyPolicy = "Forbid";
              successfulJobsHistoryLimit = 1;
              # One retry: the script is idempotent (--ignore-not-found), and a
              # failure shows up as a failed Job rather than a crash loop.
              jobTemplate.spec.backoffLimit = 1;
              jobTemplate.spec.template.spec = {
                # HOM-77 PR 3a: platform (Never) for the pruner job pods.
                priorityClassName = "platform";
                # Required for Job pods (Always is rejected); the Job retries.
                restartPolicy = "Never";
                serviceAccountName = "cnpg-backup-pruner";
                containers.pruner = {
                  # Replace only after pushing .#cnpg-backup-pruner-image to Zot;
                  # use the registry manifest digest.
                  image = "zot.${config.noosphere.domain}/homelab/cnpg-backup-pruner@sha256:c586f810a0d64e3146ede21f35f1a5966878de75f171fd9645c6658e7e554212";
                  args = [
                    "-max-age-days=35"
                    "-keep=7"
                  ];
                  securityContext = {
                    runAsNonRoot = true;
                    allowPrivilegeEscalation = false;
                    readOnlyRootFilesystem = true;
                    capabilities.drop = [ "ALL" ];
                    seccompProfile.type = "RuntimeDefault";
                  };
                  resources = {
                    requests = {
                      cpu = "10m";
                      memory = "32Mi";
                    };
                    limits = {
                      cpu = "100m";
                      memory = "128Mi";
                    };
                  };
                };
              };
            };
          };
        };
    };

  perSystem = { system, ... }: {
    nixidy.crds.definitions = {
      cloudnativepg = {
        chart = self.inputs.nixhelm.chartsDerivations.${system}.cloudnative-pg.cloudnative-pg;
        outputName = "cloudnativepg-crd.nix";
      };
      barman-cloud.chart =
        self.inputs.nixhelm.chartsDerivations.${system}.cloudnative-pg.plugin-barman-cloud;
    };
  };
}
