{ self, ... }:
let
  # The root crd.yaml in this chart has permissive schemas. Use the same
  # structural CRDs for both ArgoCD and Nixidy's generated resource options.
  crdFile = "charts/crds/crds/crd.yaml";
in
{
  nixidy.envs.prod.apps.victoria-metrics-operator =
    { charts, ... }:
    let
      namespace = "observability";
      chart = charts.victoriametrics.victoria-metrics-operator;
      # An automated sync is not retried on the same revision without this.
      # Keep the policy on VM apps as workloads are added behind the webhook.
      retry = {
        limit = 5;
        backoff = {
          duration = "30s";
          factor = 2;
          maxDuration = "5m";
        };
      };
    in
    {
      applications.victoria-metrics-crds = {
        inherit namespace;
        syncPolicy = {
          inherit retry;
          # Full schemas can exceed the client-side apply annotation limit.
          syncOptions.serverSideApply = true;
        };
        yamls = [ (builtins.readFile "${chart}/${crdFile}") ];
      };

      applications.victoria-metrics-operator = {
        inherit namespace;
        syncPolicy.retry = retry;

        ignoreDifferences.ValidatingWebhookConfiguration = {
          group = "admissionregistration.k8s.io";
          name = "victoria-metrics-operator-admission";
          jqPathExpressions = [ ".webhooks[].clientConfig.caBundle" ];
        };

        helm.releases.victoria-metrics-operator = {
          inherit chart;
          includeCRDs = false;
          values = {
            crds = {
              enabled = false;
              plain = false;
              cleanup.enabled = false;
            };
            operator.disable_prometheus_converter = true;
            global.versions = {
              metrics = "v1.157.0";
              logs = "v1.55.0";
            };
            admissionWebhooks = {
              enabled = true;
              policy = "Fail";
              certManager.enabled = true;
              # The operator needs the serving Secret before it can become
              # Ready. Publish the webhook after the Deployment is healthy.
              annotations."argocd.argoproj.io/sync-wave" = "1";
            };
            resources = {
              requests = {
                cpu = "25m";
                memory = "128Mi";
              };
              limits = {
                cpu = "200m";
                memory = "384Mi";
              };
            };
            nodeSelector."node-role.kubernetes.io/control-plane" = "true";
            affinity.nodeAffinity = {
              requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
                {
                  matchExpressions = [
                    {
                      key = "kubernetes.io/hostname";
                      operator = "In";
                      values = [
                        "luna"
                        "terra"
                      ];
                    }
                  ];
                }
              ];
              preferredDuringSchedulingIgnoredDuringExecution = [
                {
                  weight = 100;
                  preference.matchExpressions = [
                    {
                      key = "kubernetes.io/hostname";
                      operator = "In";
                      values = [ "luna" ];
                    }
                  ];
                }
              ];
            };
          };
        };
      };
    };

  perSystem = { system, ... }: {
    nixidy.crds.definitions.victoria-metrics-operator = {
      src = self.inputs.nixhelm.chartsDerivations.${system}.victoriametrics.victoria-metrics-operator;
      crds = [ crdFile ];
    };
  };
}
