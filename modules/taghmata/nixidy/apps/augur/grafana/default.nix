# Grafana, as its own ArgoCD app (owner request 2026-12-11).
#
# Split out of `prometheus-grafana` (apps/augur/prometheus-stack), which keeps
# kube-state-metrics and node-exporter. The chart is nixhelm's standalone
# grafana-community/grafana (14.8.0 at the split, byte-identical to the grafana
# subchart of the pinned kube-prometheus-stack 94.6.0 it replaced; 15.5.4 now).
#
# The Helm release identity stays `kube-prometheus-stack` ON PURPOSE: the instance
# label is the Deployment/Service selector AND the VictoriaMetrics ScrapeConfig
# selector (apps/augur/victoria-metrics/_scrapes.nix). Renaming the release would
# change immutable Deployment selectors (delete+recreate) and break the scrape.
# Keeping it makes the handover a pure ArgoCD tracking-id transfer: same object
# names, same labels, same pod template — no restart, no endpoint gap.
#
# Grafana is stateless here (storage is an emptyDir, no PVC): everything it knows
# comes from the dashboard/datasource ConfigMaps and the admin SopsSecret below.
{ self, ... }: {
  nixidy.envs.prod.apps.grafana =
    {
      config,
      charts,
      lib,
      ...
    }:
    let
      namespace = "observability";
      domain = config.noosphere.domain;

      kps = charts.prometheus-community.kube-prometheus-stack;
      releaseName = "kube-prometheus-stack";
      pve2Pool = import ../../_pve2-pool.nix;
      nixkube = import ../../../_modules/nixkube.nix;
      victorialogsPlugin = self.packages.x86_64-linux.grafana-victorialogs-plugin-installer;
    in
    {
      applications.grafana = {
        inherit namespace;
        # `observability` is created by prometheus-grafana (createNamespace there);
        # two apps must not render the same Namespace object.
        createNamespace = false;

        helm.releases = {
          grafana = {
            name = releaseName;
            chart = charts.grafana-community.grafana;
            includeCRDs = false;
            values = {
              fullnameOverride = "grafana";
              inherit (pve2Pool) tolerations;
              # Lucius while it is up, else luna: the init container below needs a
              # node that runs nixkube.
              affinity = lib.recursiveUpdate pve2Pool.affinity {
                nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
                  {
                    matchExpressions = [
                      {
                        key = "kubernetes.io/hostname";
                        operator = "In";
                        values = nixkube.nodes;
                      }
                    ];
                  }
                ];
              };
              priorityClassName = "best-effort-apps";
              admin = {
                existingSecret = "grafana-admin-secret";
                userKey = "admin-user";
                passwordKey = "admin-password";
              };
              serviceAccount.autoMount = true;
              service.portName = "http-web";
              # HOM-52: 7-day usage (VictoriaMetrics). The main grafana container
              # (p95 663 Mi over 2026-12-10..28, HOM-141, cpu p90 0.014) and the
              # two k8s-sidecar containers share sidecar.resources (sc-dashboard p95 95.4 Mi,
              # sc-datasources p95 80.1 Mi). Requests take all three out of
              # BestEffort; no CPU limits.
              resources.requests = {
                cpu = "15m";
                memory = "672Mi";
              };
              sidecar.resources.requests = {
                cpu = "5m";
                memory = "112Mi";
              };
              # HOM-71: the VictoriaLogs datasource plugin, pinned in Nix and run from
              # the Nix store through nixkube, never downloaded from grafana.com at
              # start. The plugin dir lives in the `storage` emptyDir, so the init
              # container copies it there on every pod start.
              extraContainerVolumes = [ (nixkube.volume victorialogsPlugin) ];
              extraInitContainers = [
                {
                  name = "victorialogs-plugin";
                  image = nixkube.scratchImage;
                  command = [ "${nixkube.storePath victorialogsPlugin}/bin/install-victorialogs-plugin" ];
                  resources.requests = {
                    cpu = "5m";
                    memory = "16Mi";
                  };
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    capabilities.drop = [ "ALL" ];
                    privileged = false;
                    readOnlyRootFilesystem = true;
                    runAsNonRoot = true;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  volumeMounts = [
                    nixkube.mount
                    {
                      name = "storage";
                      mountPath = "/var/lib/grafana";
                    }
                  ];
                }
              ];
              sidecar = {
                dashboards = {
                  enabled = true;
                  label = "grafana_dashboard";
                  labelValue = "1";
                  searchNamespace = "ALL";
                  provider.allowUiUpdates = false;
                };
                datasources = {
                  enabled = true;
                  label = "grafana_datasource";
                  labelValue = "1";
                };
              };
            };
          };

          # Extract provisioning assets at render time from the pinned parent chart;
          # never ship any umbrella workloads, monitoring resources, CRDs or hooks.
          # Keeps the dashboard ConfigMaps and the datasource UIDs (`prometheus`,
          # `alertmanager`) exactly as they were, so dashboards keep resolving.
          grafana-provisioning = {
            name = releaseName;
            chart = kps;
            includeCRDs = false;
            values = {
              fullnameOverride = "prometheus";
              grafana.sidecar.datasources = {
                url = "http://vmsingle-victoria-metrics.observability.svc:8428";
                alertmanager.url = "http://vmalertmanager-victoria-metrics.observability.svc:9093";
              };
              kubeControllerManager.enabled = false;
              kubeEtcd.enabled = false;
              kubeScheduler.enabled = false;
              kubeProxy.enabled = false;
              kubeApiServer.enabled = true;
            };
            transformer = lib.filter (
              object:
              object.kind == "ConfigMap"
              && (
                (object.metadata.labels.grafana_dashboard or "") == "1"
                || object.metadata.name == "prometheus-grafana-datasource"
              )
            );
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
        ];

        ingresses.grafana-ip-root = {
          namespace = "observability";
          host = "grafana.${domain}";
          service = "grafana";
          port = 80;
          tlsSecret = "grafana-tls";
          auth.native = "Grafana's own login, the local admin only; Pocket ID OIDC is still to do (HOM-76)";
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
}
