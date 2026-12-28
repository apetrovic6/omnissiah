{ ... }: {
  nixidy.envs.prod.apps.trivy-operator =
    {
      charts,
      lib,
      pkgs,
      ...
    }:
    let
      namespace = "trivy-system";
      priorityClassName = "best-effort-apps";
      inherit (import ../../_pve2-pool.nix) affinity tolerations;
      javaCache = "trivy-java-db";
      javaRepository = "aquasecurity/trivy-java-db";
      imageCache = "/tmp/trivy/.cache";
      javaVolume = {
        name = javaCache;
        persistentVolumeClaim.claimName = javaCache;
      };
      dashboard = pkgs.fetchurl {
        url = "https://grafana.com/api/dashboards/17813/revisions/2/download";
        hash = "sha256-338Y25KqHSmnX0QYdhWMYILB+VQx606wDdjA/bayodo=";
      };
    in
    {
      applications.trivy-operator = {
        inherit namespace;
        createNamespace = true;
        # Automated sync, the repo default (the first rollout was manual). SSA avoids large CRD
        # last-applied annotations.
        syncPolicy.syncOptions.serverSideApply = true;

        resources.persistentVolumeClaims.${javaCache}.spec = {
          # Lucius has NFS CSI but no Longhorn CSI. Scan pods need to mount this
          # on Lucius or a fallback node while the updater is still running.
          accessModes = [ "ReadWriteMany" ];
          storageClassName = "synology-nfs";
          resources.requests.storage = "5Gi";
        };

        resources.configMaps.trivy-operator-dashboard = {
          metadata.labels.grafana_dashboard = "1";
          # Grafana provisioning does not resolve import wizard placeholders.
          data."trivy-operator.json" = builtins.toJSON (
            removeAttrs (builtins.fromJSON (
              lib.replaceStrings [ "\${DS_PROMETHEUS}" ] [ "prometheus" ] (builtins.readFile dashboard)
            )) [ "__inputs" ]
          );
        };

        helm.releases.trivy-operator = {
          inherit namespace;
          # Upstream's latest stable chart 0.39.0 (operator 0.37.0), already in the lock.
          chart = charts.aqua.trivy-operator;
          includeCRDs = true;
          values = {
            inherit affinity tolerations priorityClassName;
            # Keep kube-system. Trivy already skips Jobs owned by CronJobs and
            # scans their parent template instead of every invocation.
            excludeNamespaces = "trivy-system";
            operator = {
              scanJobsConcurrentLimit = 1;
              scanJobTimeout = "10m";
              vulnerabilityScannerEnabled = true;
              exposedSecretScannerEnabled = true;
              configAuditScannerEnabled = false;
              rbacAssessmentScannerEnabled = false;
              infraAssessmentScannerEnabled = false;
              clusterComplianceEnabled = false;
              sbomGenerationEnabled = false;
              builtInTrivyServer = true;
              metricsVulnIdEnabled = true;
              # Zot homelab/* and the upstream registries allow anonymous pulls.
              accessGlobalSecretsAndServiceAccount = false;
            };
            compliance.specs = [ ];
            resources = {
              # The vuln_id metrics (metricsVulnIdEnabled) over ~260 reports sit
              # at ~250 MiB: a 256 MiB limit OOM-killed it every ~15 min.
              requests = {
                cpu = "50m";
                memory = "384Mi";
              };
              limits.memory = "768Mi";
            };
            trivyOperator = {
              scanJobAffinity = affinity;
              scanJobTolerations = tolerations;
              scanJobPodPriorityClassName = priorityClassName;
              scanJobPodTemplatePodSecurityContext = {
                runAsUser = 65534;
                runAsNonRoot = true;
              };
              scanJobCustomVolumes = [ javaVolume ];
              scanJobCustomVolumesMount = [
                {
                  name = javaCache;
                  mountPath = "${imageCache}/java-db";
                  readOnly = true;
                }
              ];
            };
            trivy = {
              inherit priorityClassName;
              mode = "ClientServer";
              serverServiceName = "trivy-server";
              storageClassEnabled = false;
              skipJavaDBUpdate = true;
              javaDbRegistry = "ghcr.io";
              javaDbRepository = javaRepository;
              dbRegistry = "ghcr.io";
              dbRepository = "aquasecurity/trivy-db";
              imageScanCacheDir = imageCache;
              timeout = "9m0s";
              resources = {
                requests = {
                  cpu = "100m";
                  memory = "128Mi";
                };
                limits = {
                  cpu = "500m";
                  memory = "512Mi";
                };
              };
              server.resources = {
                requests = {
                  cpu = "75m";
                  memory = "256Mi";
                };
                limits = {
                  cpu = "1";
                  memory = "1Gi";
                };
              };
            };
          };

          transformer =
            objects:
            map
              (
                object:
                if object.kind != "StatefulSet" || object.metadata.name != "trivy-server" then
                  object
                else
                  let
                    pod = object.spec.template.spec;
                    server = builtins.head pod.containers;
                  in
                  object
                  // {
                    spec = object.spec // {
                      template = object.spec.template // {
                        spec = pod // {
                          # The chart passes selector/tolerations to the server, but not affinity.
                          inherit affinity;
                          # The CVE DB lives in an emptyDir, so a restarted server downloads
                          # it again from ghcr.io before /healthz answers. The chart's
                          # liveness probe allows ~105 s; a slower download got the container
                          # killed mid-way and restarted from zero, forever (seen during the
                          # RKE2 1.37 rollout, 2026-12-20). A startup probe holds liveness
                          # off for up to 15 minutes.
                          containers = [
                            (
                              server
                              // {
                                startupProbe = server.livenessProbe // {
                                  initialDelaySeconds = 5;
                                  periodSeconds = 10;
                                  failureThreshold = 90;
                                };
                              }
                            )
                          ]
                          ++ builtins.tail pod.containers;
                          volumes =
                            map (
                              volume: if volume.name == "data" then volume // { emptyDir.sizeLimit = "5Gi"; } else volume
                            ) pod.volumes
                            ++ [ javaVolume ];
                          # In client/server mode the CVE DB is fetched by the server, but
                          # Java archive identification still runs in the client. Seed and
                          # refresh one Java index before the server starts accepting scans.
                          initContainers = [
                            {
                              name = "java-db";
                              inherit (server) image imagePullPolicy;
                              restartPolicy = "Always";
                              command = [
                                "/bin/sh"
                                "-ec"
                              ];
                              args = [
                                ''
                                  while true; do
                                    # Stage on the same filesystem so readers never see a partial DB.
                                    rm -f /java/.refresh/java-db/trivy-java.db /java/.refresh/java-db/metadata.json
                                    if trivy image --cache-dir /java/.refresh --download-java-db-only \
                                      --java-db-repository ghcr.io/${javaRepository} --no-progress --timeout 15m \
                                      && mv -f /java/.refresh/java-db/trivy-java.db /java/trivy-java.db \
                                      && mv -f /java/.refresh/java-db/metadata.json /java/metadata.json; then
                                      sleep 86400
                                    else
                                      sleep 300
                                    fi
                                  done
                                ''
                              ];
                              startupProbe = {
                                exec.command = [
                                  "/bin/sh"
                                  "-ec"
                                  "test -s /java/trivy-java.db && test -s /java/metadata.json"
                                ];
                                periodSeconds = 10;
                                failureThreshold = 120;
                              };
                              resources = {
                                requests = {
                                  cpu = "50m";
                                  memory = "64Mi";
                                };
                                limits = {
                                  cpu = "500m";
                                  # 210Mi peak; downloads fill the page cache (HOM-141).
                                  memory = "512Mi";
                                };
                              };
                              securityContext = {
                                allowPrivilegeEscalation = false;
                                readOnlyRootFilesystem = true;
                                capabilities.drop = [ "ALL" ];
                              };
                              volumeMounts = [
                                {
                                  name = javaCache;
                                  mountPath = "/java";
                                }
                                {
                                  name = "tmp-data";
                                  mountPath = "/tmp";
                                }
                              ];
                            }
                          ];
                        };
                      };
                    };
                  }
              )
              (
                lib.filter (
                  # Do not expose matched secrets to generic Kubernetes view/edit/admin roles.
                  object:
                  object.kind != "ClusterRole" || object.metadata.name != "aggregate-exposed-secret-reports-view"
                ) objects
              );
        };
      };
    };
}
