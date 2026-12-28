# Independent alerting watchdog and health prober (HOM-137 N5/N15).
#
# Mounts `_prober.py` via ConfigMap onto the repo's pinned stock Python 3.14
# Alpine image (`IfNotPresent`, no custom image, no Harbor dependency).
# Runs on the control plane (`luna`) with least-privilege RBAC (`get` only on
# Node `lucius`) so alerting stays alive when `lucius` or VMSingle is down.
{
  cartographa,
  namespace,
  partOfLabels,
  pythonImage,
  lunaAffinity,
  vlURL,
}:
let
  name = "victoria-metrics-prober";
  labels = partOfLabels // {
    "app.kubernetes.io/name" = name;
    "app.kubernetes.io/component" = "prober";
  };
in
{
  serviceAccounts.${name} = {
    metadata = { inherit namespace labels; };
  };

  # Least-privilege RBAC: read ONLY the single named Node `lucius`.
  clusterRoles."${name}-lucius-node" = {
    metadata.labels = labels;
    rules = [
      {
        apiGroups = [ "" ];
        resources = [ "nodes" ];
        resourceNames = [ "lucius" ];
        verbs = [ "get" ];
      }
    ];
  };

  clusterRoleBindings."${name}-lucius-node" = {
    metadata.labels = labels;
    roleRef = {
      apiGroup = "rbac.authorization.k8s.io";
      kind = "ClusterRole";
      name = "${name}-lucius-node";
    };
    subjects = [
      {
        kind = "ServiceAccount";
        inherit name namespace;
      }
    ];
  };

  configMaps.${name} = {
    metadata = { inherit namespace labels; };
    data."prober.py" = builtins.readFile ./_prober.py;
  };

  services.${name} = {
    metadata = { inherit namespace labels; };
    spec = {
      selector."app.kubernetes.io/name" = name;
      ports = [
        {
          name = "metrics";
          port = 9102;
          targetPort = "metrics";
          protocol = "TCP";
        }
      ];
    };
  };

  deployments.${name} = {
    metadata = { inherit namespace labels; };
    spec = {
      replicas = 1;
      strategy.type = "Recreate";
      selector.matchLabels."app.kubernetes.io/name" = name;
      template = {
        metadata = {
          inherit labels;
          # Restart the prober automatically whenever `_prober.py` changes.
          annotations."checksum/script" = builtins.hashString "sha256" (builtins.readFile ./_prober.py);
        };
        spec = {
          # HOM-77 PR 3a: platform (Never); the watchdog outlives app pressure.
          priorityClassName = "platform";
          serviceAccountName = name;
          automountServiceAccountToken = true;
          affinity = lunaAffinity;
          securityContext = {
            runAsNonRoot = true;
            runAsUser = 65534;
            runAsGroup = 65534;
            seccompProfile.type = "RuntimeDefault";
          };
          containers = [
            {
              name = "prober";
              image = pythonImage;
              imagePullPolicy = "IfNotPresent";
              command = [
                "python3"
                "-u"
                "/scripts/prober.py"
              ];
              env = [
                {
                  name = "ALERTMANAGER_URL";
                  value = "http://vmalertmanager-victoria-metrics.${namespace}.svc.cluster.local:9093";
                }
                {
                  name = "VM_URL";
                  value = "http://vmsingle-victoria-metrics.${namespace}.svc.cluster.local:8428";
                }
                {
                  name = "VL_URL";
                  value = vlURL;
                }
                {
                  name = "CHECK_LOGS_MOUNT";
                  value = "true";
                }
                {
                  name = "TARGET_NODE";
                  value = "lucius";
                }
                {
                  # Direct node-exporter probe on lucius so disk-missing,
                  # read-only, and low-space alerts work even if VMSingle is down.
                  name = "LUCIUS_NODE_EXPORTER_URL";
                  value = "http://${cartographa.hosts.lucius.ip}:9100/metrics";
                }
                {
                  name = "METRICS_MOUNTPOINT";
                  value = "/mnt/victoria-metrics";
                }
                {
                  name = "HTTP_TIMEOUT_SECONDS";
                  value = "2.0";
                }
                {
                  name = "HEARTBEAT_INTERVAL_SECONDS";
                  value = "30";
                }
                {
                  name = "PROBE_INTERVAL_SECONDS";
                  value = "10";
                }
                {
                  name = "ALERT_LEASE_SECONDS";
                  value = "180";
                }
                {
                  name = "FAIL_THRESHOLD";
                  value = "3";
                }
                {
                  name = "FRESHNESS_MAX_AGE_SECONDS";
                  value = "180";
                }
                {
                  name = "METRICS_PORT";
                  value = "9102";
                }
              ];
              ports = [
                {
                  name = "metrics";
                  containerPort = 9102;
                  protocol = "TCP";
                }
              ];
              livenessProbe = {
                httpGet = {
                  path = "/healthz";
                  port = "metrics";
                };
                initialDelaySeconds = 10;
                periodSeconds = 15;
                timeoutSeconds = 2;
                failureThreshold = 3;
              };
              readinessProbe = {
                httpGet = {
                  path = "/healthz";
                  port = "metrics";
                };
                initialDelaySeconds = 5;
                periodSeconds = 10;
                timeoutSeconds = 2;
                failureThreshold = 3;
              };
              securityContext = {
                allowPrivilegeEscalation = false;
                readOnlyRootFilesystem = true;
                capabilities.drop = [ "ALL" ];
              };
              resources = {
                requests = {
                  cpu = "10m";
                  memory = "32Mi";
                };
                limits = {
                  cpu = "100m";
                  memory = "96Mi";
                };
              };
              volumeMounts = [
                {
                  name = "scripts";
                  mountPath = "/scripts";
                  readOnly = true;
                }
              ];
            }
          ];
          volumes = [
            {
              name = "scripts";
              configMap.name = name;
            }
          ];
        };
      };
    };
  };
}
