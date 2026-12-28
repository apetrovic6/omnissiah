# Descheduler (HOM-200): moves pods back off the nodes that filled up while the
# others were down. After a reboot or an outage the scheduler packs everything
# onto the nodes that came back first, and nothing moves it back: on
# 2026-12-11 terra and sol were at 98% and 97% of their allocatable memory in
# requests, luna at 65%.
#
# LIVE since 2026-12-11 (dry-run plan: terra overutilized at 98% memory requests,
# luna/sol targets). Every 30 min it evicts at most 3 pods per node, 5 per run.
# Kill switch: scale the Deployment to 0, or set `cmdOptions.dry-run = true` again.
# Read it with `kubectl --context default -n descheduler logs deploy/descheduler`.
# Turning it on for real is deleting that one line; plan and expected moves in
# ~/.herdr/notes/hom200-descheduler-plan.md.
#
# - A CronJob every 30 minutes, not a Deployment: nothing runs between passes,
#   and a run that fails leaves no state behind.
# - terra, luna, sol and lucius (the policy's nodeSelector). mars stays out
#   (tainted, nothing runs there). lucius is the opt-in pve2 worker: only pods
#   with the `taghmata.omnissiah.uk/node-pool=pve2` toleration can run there,
#   so nodeFit=true stops LowNodeUtilization from evicting anything else toward
#   it while it is under 70%.
# - RemovePodsViolatingNodeAffinity with `nodeAffinityType: [preferred...]` in
#   the Deschedule extension point: a Tier A pod carrying only a *soft* pve2
#   preference that is running on luna/sol/terra is evicted once lucius is
#   schedulable again (a "better" node), so it moves back after an outage.
# - LowNodeUtilization on memory requests only. A node is underutilized only if
#   it is under the thresholds for every resource given; luna's CPU requests
#   are at 81%, so with CPU in the thresholds nothing would ever qualify.
#   Under 70% is a target, over 85% a source. CPU and pod count default to
#   100%, so they never make a node a source, but evictions still stop once
#   the targets' free CPU is used up.
# - What is never evicted: kube-system and the other system namespaces below,
#   CNPG instances (cnpg.io/cluster; the operator places them and their PVs pin
#   them to a node), static pods, DaemonSet pods, pods at or above
#   platform-critical priority, pods with an emptyDir or hostPath (the default
#   PodsWithLocalStorage protection, kept), and pods with a PVC on a node-local
#   storage class. forgejo and ncps are excluded because the CI slots use them.
# - Pods younger than an hour are left alone, so a pod moved by one pass is not
#   moved again by the next.
{ ... }:
{
  nixidy.envs.prod.apps.descheduler =
    { charts, ... }:
    let
      namespace = "descheduler";

      # Never evicted from, whatever the plugin.
      excludedNamespaces = [
        namespace
        "kube-system"
        "kube-public"
        "kube-node-lease"
        "calico-system"
        "tigera-operator"
        "longhorn-system"
        "csi-nfs"
        "local-path-storage"
        "metallb-system"
        "cnpg-system"
        # The application controller holds the cluster's sync state.
        "argocd"
        # Used by the CI slots: an eviction mid-job fails the job.
        "forgejo"
        "ncps"
        # A restore test can't move: its volumes are on lucius (HOM-174).
        "restore-tests"
      ];

      # Their volumes are on one node, so an evicted pod can only come back to
      # the node it left.
      nodeLocalStorageClasses = [
        "local-path"
        "local-path-cnpg"
        "victoria-local"
        "longhorn-cnpg-strict-local"
        "longhorn-rec-delete-strict-local"
      ];
    in
    {
      applications.descheduler = {
        inherit namespace;
        createNamespace = true;

        # HOM-77: the Tier A stateless apps moved to lucius run under this
        # PriorityClass so node pressure evicts them before anything else and
        # they never preempt a pod themselves.
        resources.priorityClasses.best-effort-apps = {
          description = "Best-effort Tier A apps that prefer the pve2 (lucius) worker but fall back to luna/sol/terra. Lowest priority, never preempts: they are evicted first under node pressure.";
          globalDefault = false;
          preemptionPolicy = "Never";
          value = -100;
        };

        helm.releases.descheduler = {
          chart = charts.kubernetes-sigs.descheduler;

          values = {
            # A long-running Deployment, not a CronJob. In dry-run
            # mode the first cycle of a process runs against a fake cache that has not
            # synced yet and sees no pods (kubernetes-sigs/descheduler#1943, fix #1949
            # unreleased), so every CronJob run reported zero usage. From the second
            # cycle on, a Deployment sees the real cluster; kept live too (one small
            # pod), so a dry-run can be switched back on at any time.
            kind = "Deployment";
            # The chart's metrics Service (headless, port http-metrics/10258,
            # HTTPS with a self-signed cert). VMAgent scrapes it via the
            # `descheduler` VMServiceScrape in apps/augur/victoria-metrics.
            service.enabled = true;
            deschedulingInterval = "30m";
            # CronJob mode: off the hour and the half hour, when the other CronJobs start.
            schedule = "7,37 * * * *";
            startingDeadlineSeconds = 300;
            activeDeadlineSeconds = 600;
            successfulJobsHistoryLimit = 3;
            failedJobsHistoryLimit = 3;

            cmdOptions = {
              v = 3;
            };

            # The chart's default is system-cluster-critical, which on full
            # nodes would preempt application pods to run a pass. `platform`
            # has preemptionPolicy: Never, so it never preempts while staying
            # above default/best-effort apps under memory pressure (HOM-77).
            priorityClassName = "platform";

            # The chart asks for 500m/256Mi. It lists pods and nodes once per
            # run in a five-node cluster.
            resources = {
              requests = {
                cpu = "20m";
                memory = "64Mi";
              };
              limits.memory = "256Mi";
            };

            deschedulerPolicy = {
              nodeSelector = "kubernetes.io/hostname in (terra,luna,sol,lucius)";
              maxNoOfPodsToEvictPerNode = 3;
              maxNoOfPodsToEvictTotal = 5;

              profiles = [
                {
                  name = "default";
                  pluginConfig = [
                    {
                      name = "DefaultEvictor";
                      args = {
                        # Evict only if the pod fits on another node.
                        nodeFit = true;
                        minPodAge = "1h";
                        priorityThreshold.name = "platform-critical";
                        namespaceLabelSelector.matchExpressions = [
                          {
                            key = "kubernetes.io/metadata.name";
                            operator = "NotIn";
                            values = excludedNamespaces;
                          }
                        ];
                        labelSelector.matchExpressions = [
                          {
                            key = "cnpg.io/cluster";
                            operator = "DoesNotExist";
                          }
                        ];
                        podProtections = {
                          extraEnabled = [ "PodsWithPVC" ];
                          config.PodsWithPVC.protectedStorageClasses = map (name: {
                            inherit name;
                          }) nodeLocalStorageClasses;
                        };
                      };
                    }
                    { name = "RemoveDuplicates"; }
                    {
                      name = "RemovePodsViolatingTopologySpreadConstraint";
                      args.constraints = [ "DoNotSchedule" ];
                    }
                    {
                      name = "RemovePodsViolatingNodeAffinity";
                      args.nodeAffinityType = [ "preferredDuringSchedulingIgnoredDuringExecution" ];
                    }
                    {
                      name = "LowNodeUtilization";
                      args = {
                        thresholds.memory = 70;
                        targetThresholds.memory = 85;
                        evictionLimits.node = 3;
                      };
                    }
                  ];
                  plugins.balance.enabled = [
                    "RemoveDuplicates"
                    "RemovePodsViolatingTopologySpreadConstraint"
                    "LowNodeUtilization"
                  ];
                  plugins.deschedule.enabled = [
                    "RemovePodsViolatingNodeAffinity"
                  ];
                }
              ];
            };
          };
        };
      };
    };
}
