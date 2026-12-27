# Cluster PriorityClasses for taghmata (HOM-77). Kept in their own Application
# rather than in descheduler so critical workloads do not depend on an optional
# balancing controller. best-effort-apps stays in descheduler to avoid pruning
# an in-use PriorityClass. docs/manual.md "PriorityClasses,
# PodDisruptionBudgets and node drains (HOM-77)".
{ ... }:
{
  nixidy.envs.prod.apps.priority-classes =
    { ... }:
    {
      applications.priority-classes = {
        namespace = "kube-system";
        createNamespace = false;

        resources.priorityClasses = {
          platform-critical = {
            metadata.annotations."argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
            description = "Critical ingress, auth, secrets, network, storage and database workloads. Below longhorn-critical and system-*; preempts lower-priority pods when a node recovers.";
            globalDefault = false;
            preemptionPolicy = "PreemptLowerPriority";
            value = 1000000;
          };

          platform = {
            metadata.annotations."argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
            description = "Platform services (GitOps, CI, registries, alerting, cert-manager). Schedules ahead of user apps and is evicted after them, but never preempts running pods.";
            globalDefault = false;
            preemptionPolicy = "Never";
            value = 100000;
          };
        };
      };
    };
}
