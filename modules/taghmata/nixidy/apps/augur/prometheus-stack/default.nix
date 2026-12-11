{ ... }: {
  nixidy.envs.prod.apps.grafana =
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

      kps = charts.prometheus-community.kube-prometheus-stack;
      releaseName = "kube-prometheus-stack";
      ntfySecretYaml = vars.shared "ntfy-access" "alertmanager-ntfy";

      subchart = chart: values: {
        name = releaseName;
        chart = "${kps}/charts/${chart}";
        includeCRDs = false;
        inherit values;
      };
    in
    {
      applications.prometheus-grafana = {
        inherit namespace;
        createNamespace = true;

        helm.releases = {
          grafana = subchart "grafana" {
            fullnameOverride = "grafana";
            admin = {
              existingSecret = "grafana-admin-secret";
              userKey = "admin-user";
              passwordKey = "admin-password";
            };
            serviceAccount.autoMount = true;
            service.portName = "http-web";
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

          kube-state-metrics = subchart "kube-state-metrics" {
            fullnameOverride = "kube-state-metrics";
            releaseLabel = true;
            prometheusScrape = false;
            # Glance uses the last backup timestamp from Longhorn BackupVolume.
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

          prometheus-node-exporter = subchart "prometheus-node-exporter" {
            releaseLabel = true;
            prometheusScrape = false;
            image.distroless = true;
            podLabels.jobLabel = "node-exporter";
            service = {
              portName = "http-metrics";
              labels.jobLabel = "node-exporter";
            };
          };

          # Extract provisioning assets at render time; never ship any umbrella
          # workloads, monitoring resources, CRDs or hooks.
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
        ]
        # Preserve the Alertmanager ntfy SopsSecret's Argo owner. Pruning and
        # recreating it under another app could interrupt VM notifications.
        ++ lib.optional (builtins.pathExists ntfySecretYaml) (builtins.readFile ntfySecretYaml);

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
}
