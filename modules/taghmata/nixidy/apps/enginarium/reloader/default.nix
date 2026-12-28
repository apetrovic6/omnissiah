# Reloader (HOM-100): rolls a workload when a Secret or ConfigMap it reads changes,
# so a sops-secrets-operator rotation (HOM-97) or a new clan var reaches the running
# pod instead of waiting for a chance restart. Needed before HOM-97 rotation.
#
# Opt-in only: nothing restarts unless its workload carries
# `reloader.stakater.com/auto: "true"` (the templates/apps add it via the shared
# _modules/reloader.nix helper). autoReloadAll stays false, so operators' pods
# (CNPG, Longhorn, Garage) and every unannotated workload are never touched.
#
# Least RBAC: scoped namespace mode, not global. watchGlobally=false + namespaces
# renders a Role+RoleBinding per watched namespace and NO ClusterRole, so Reloader
# can read Secrets only in the opted-in apps' namespaces. Cost: opting in an app in
# a new namespace means adding it to `namespaces` below and re-rendering. The release
# namespace is always watched too (for the runtime meta-info ConfigMap).
#
# ArgoCD: the `annotations` reload strategy writes reloader.stakater.com/last-reloaded-from
# to the pod template; each opted-in Application ignores that pointer (_modules/reloader.nix)
# so a reload never shows OutOfSync or fights selfHeal (HOM-85). The env-vars strategy
# would inject a STAKATER_* env var ArgoCD counts as drift.
#
# A rewrite of a Secret with unchanged data (new resourceVersion) does NOT restart
# pods: Reloader compares a SHA of the data only (handler/update.go, util.GetSHAfromSecret).
#
# Kill switch: scale the Deployment to 0. Read it with
# `kubectl --context default -n reloader logs deploy/reloader`.
# docs/manual.md "Reloader (HOM-100)".
{ ... }:
{
  nixidy.envs.prod.apps.reloader =
    { charts, lib, ... }:
    let
      namespace = "reloader";

      # The opted-in apps' namespaces (HOM-100): pilot, and the yarr *arr apps that
      # read arr-api-keys. Add a namespace here when opting in an app that lives in
      # a new one, or Reloader will not see its Secrets.
      watchedNamespaces = [
        "pilot"
        "yarr"
      ];
    in
    {
      applications.reloader = {
        inherit namespace;
        createNamespace = true;

        helm.releases.reloader = {
          chart = charts.stakater.reloader;
          # Match the cluster's RKE2 minor (modules/taghmata/rke2/_version.nix = 1_37)
          # so the chart's Capabilities checks render rbac.authorization.k8s.io/v1.
          extraOpts = [
            "--kube-version"
            "1.37.0"
          ];

          # Scoped mode renders one Role + RoleBinding per watched namespace, all named
          # `reloader-role` / `reloader-role-binding`. nixidy keys resources by kind+name
          # (not namespace), so same-named objects in different namespaces collide. Suffix
          # each with its namespace, and follow the RoleBinding's roleRef; the rules and
          # subjects are unchanged.
          transformer = map (
            obj:
            if obj.kind == "Role" && obj.metadata.name == "reloader-role" then
              lib.recursiveUpdate obj { metadata.name = "reloader-role-${obj.metadata.namespace}"; }
            else if obj.kind == "RoleBinding" && obj.metadata.name == "reloader-role-binding" then
              lib.recursiveUpdate obj {
                metadata.name = "reloader-role-binding-${obj.metadata.namespace}";
                roleRef.name = "reloader-role-${obj.metadata.namespace}";
              }
            else
              obj
          );

          values = {
            fullnameOverride = "reloader";

            image = {
              repository = "ghcr.io/stakater/reloader";
              tag = "v1.4.25";
              # The multi-arch index digest of ghcr.io/stakater/reloader:v1.4.25
              # (chart 2.2.21, appVersion v1.4.25). Verified with skopeo; the digest
              # takes precedence over the tag in the rendered image.
              digest = "sha256:db8b1818f5da373ab85c05b30220fcae80a9ac0532052e6d68a6a5999111f18f";
            };

            reloader = {
              # Opt-in only; never reload an unannotated workload.
              autoReloadAll = false;
              # Pod-template annotation, not a STAKATER_* env var: ArgoCD ignores it
              # per Application, so no OutOfSync / selfHeal fight.
              reloadStrategy = "annotations";
              # Scoped mode: per-namespace Roles, no cluster-wide Secret read.
              watchGlobally = false;
              namespaces = watchedNamespaces;
              # Only Deployments are opted in; never act on Jobs/CronJobs (recyclarr).
              ignoreJobs = true;
              ignoreCronJobs = true;
              # React to data updates only, not Secret creation/deletion.
              reloadOnCreate = false;
              reloadOnDelete = false;
              readOnlyRootFileSystem = true;

              deployment = {
                # HOM-77 PR 3a: platform (Never); chart 2.2.21
                # reloader.deployment.priorityClassName.
                priorityClassName = "platform";
                # Starting estimate for a controller watching a few namespaces; tune
                # from VictoriaMetrics usage once live (HOM-52), like the other apps.
                resources = {
                  requests = {
                    cpu = "10m";
                    memory = "64Mi";
                  };
                  limits.memory = "256Mi";
                };
                containerSecurityContext = {
                  allowPrivilegeEscalation = false;
                  readOnlyRootFilesystem = true;
                  capabilities.drop = [ "ALL" ];
                };
              };

              # The metrics Service (port http/9090). VMAgent scrapes it via the
              # `reloader` VMServiceScrape in apps/augur/victoria-metrics/_scrapes.nix.
              service.port = 9090;
            };
          };
        };
      };
    };
}
