# VictoriaMetrics backup CronJobs to Garage (`garage-backup`).
#
# 1. Nightly `victoria-metrics-backup` (03:30 UTC on lucius, `Forbid`):
#    - initContainer `gc-stale-snapshots` (stock Python): removes stale VMSingle
#      snapshots older than 2h left behind by aborted runs (authenticated via
#      mounted `victoria-metrics-snapshot-auth` key).
#    - container `vmbackup-latest` (`victoriametrics/vmbackup:v1.157.0`):
#      mounts VMSingle's PVC read-only and uploads incrementally to
#      `s3://victoria-metrics-backup/latest` (bounded concurrency 2, 20 MiB/s).
#
# 2. Weekly `victoria-metrics-backup-weekly` (Sun 04:30 UTC on luna, `Forbid`):
#    Uses native `vmbackup -origin` server-side copy across two fixed weekly
#    slots (`weekly/current` and `weekly/previous`), requiring zero custom S3
#    CopyObject or pruning code:
#    - initContainer `bootstrap-weekly`: Week-1 only seed of empty metadata if
#      `weekly/current/backup_metadata.ignore` returns 404 (no-op once present).
#    - initContainer `rotate-current-to-previous`: `vmbackup -origin=weekly/current
#      -dst=weekly/previous -s3SkipTaggingDirective=true`.
#    - container `snapshot-latest-to-current`: `vmbackup -origin=latest
#      -dst=weekly/current -s3SkipTaggingDirective=true`.
{
  namespace,
  partOfLabels,
  pythonImage,
  vmVersion,
  luciusAffinity,
  luciusTolerations,
  lunaAffinity,
  snapshotAuthSecretName,
}:
let
  name = "victoria-metrics-backup";
  weeklyName = "${name}-weekly";
  helperConfigMap = "${name}-helper";
  s3SecretName = "${name}-s3-secret-key";
  bucket = name;
  s3Endpoint = "http://garage-backup.garage-operator.svc.cluster.local:3900";
  vmUrl = "http://vmsingle-victoria-metrics.${namespace}.svc.cluster.local:8428";
  scriptChecksum = builtins.hashString "sha256" (builtins.readFile ./_backup-helper.py);

  labels = partOfLabels // {
    "app.kubernetes.io/name" = name;
    "app.kubernetes.io/component" = "backup";
  };

  weeklyLabels = partOfLabels // {
    "app.kubernetes.io/name" = weeklyName;
    "app.kubernetes.io/component" = "backup";
  };

  s3Env = [
    {
      name = "AWS_REGION";
      value = "backup";
    }
    {
      name = "AWS_ACCESS_KEY_ID";
      valueFrom.secretKeyRef = {
        name = s3SecretName;
        key = "AWS_ACCESS_KEY_ID";
      };
    }
    {
      name = "AWS_SECRET_ACCESS_KEY";
      valueFrom.secretKeyRef = {
        name = s3SecretName;
        key = "AWS_SECRET_ACCESS_KEY";
      };
    }
  ];

  containerSecCtx = {
    allowPrivilegeEscalation = false;
    readOnlyRootFilesystem = true;
    capabilities.drop = [ "ALL" ];
  };

  resources = {
    requests = {
      cpu = "25m";
      memory = "64Mi";
    };
    limits = {
      cpu = "250m";
      memory = "256Mi";
    };
  };

  vmbackupCopyContainer =
    {
      containerName,
      origin,
      dst,
    }:
    {
      name = containerName;
      image = "victoriametrics/vmbackup:${vmVersion}";
      imagePullPolicy = "IfNotPresent";
      args = [
        "-origin=s3://${bucket}/${origin}"
        "-dst=s3://${bucket}/${dst}"
        "-customS3Endpoint=${s3Endpoint}"
        "-s3ForcePathStyle=true"
        "-s3SkipTaggingDirective=true"
        "-concurrency=2"
        "-loggerFormat=json"
      ];
      env = s3Env;
      securityContext = containerSecCtx;
      inherit resources;
    };
in
{
  configMaps.${helperConfigMap} = {
    metadata = { inherit namespace labels; };
    data."backup-helper.py" = builtins.readFile ./_backup-helper.py;
  };

  cronJobs.${name} = {
    metadata = { inherit namespace labels; };
    spec = {
      schedule = "30 3 * * *";
      timeZone = "UTC";
      concurrencyPolicy = "Forbid";
      startingDeadlineSeconds = 3600;
      successfulJobsHistoryLimit = 3;
      failedJobsHistoryLimit = 3;
      jobTemplate = {
        metadata.labels = labels;
        spec = {
          backoffLimit = 1;
          activeDeadlineSeconds = 7200;
          template = {
            metadata = {
              inherit labels;
              annotations."checksum/script" = scriptChecksum;
            };
            spec = {
              # HOM-77 PR 3a: platform (Never) for the backup job pods.
              priorityClassName = "platform";
              restartPolicy = "Never";
              automountServiceAccountToken = false;
              # Must run on lucius to read VMSingle's local data PV snapshots.
              nodeSelector = {
                "kubernetes.io/hostname" = "lucius";
                "taghmata.omnissiah.uk/node-pool" = "pve2";
              };
              affinity = luciusAffinity;
              tolerations = luciusTolerations;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 1000;
                runAsGroup = 1000;
                fsGroup = 1000;
                seccompProfile.type = "RuntimeDefault";
              };
              initContainers = [
                {
                  name = "gc-stale-snapshots";
                  image = pythonImage;
                  imagePullPolicy = "IfNotPresent";
                  command = [
                    "python3"
                    "-u"
                    "/scripts/backup-helper.py"
                    "gc-snapshots"
                  ];
                  env = [
                    {
                      name = "VM_URL";
                      value = vmUrl;
                    }
                    {
                      name = "STALE_SNAPSHOT_MAX_AGE_SECONDS";
                      value = "7200";
                    }
                    {
                      name = "SNAPSHOT_AUTH_KEY_FILE";
                      value = "/etc/vm/snapshot-auth/key";
                    }
                  ];
                  securityContext = containerSecCtx;
                  inherit resources;
                  volumeMounts = [
                    {
                      name = "scripts";
                      mountPath = "/scripts";
                      readOnly = true;
                    }
                    {
                      name = "snapshot-auth";
                      mountPath = "/etc/vm/snapshot-auth";
                      readOnly = true;
                    }
                  ];
                }
              ];
              containers = [
                {
                  name = "vmbackup-latest";
                  image = "victoriametrics/vmbackup:${vmVersion}";
                  imagePullPolicy = "IfNotPresent";
                  args = [
                    "-storageDataPath=/victoria-metrics-data"
                    "-snapshot.createURL=${vmUrl}/snapshot/create?authKey=$(SNAPSHOT_AUTH_KEY)"
                    "-snapshot.deleteURL=${vmUrl}/snapshot/delete?authKey=$(SNAPSHOT_AUTH_KEY)"
                    "-dst=s3://${bucket}/latest"
                    "-customS3Endpoint=${s3Endpoint}"
                    "-s3ForcePathStyle=true"
                    "-concurrency=2"
                    "-maxBytesPerSecond=20MiB"
                    "-loggerFormat=json"
                  ];
                  env = s3Env ++ [
                    {
                      name = "SNAPSHOT_AUTH_KEY";
                      valueFrom.secretKeyRef = {
                        name = snapshotAuthSecretName;
                        key = "key";
                      };
                    }
                  ];
                  securityContext = containerSecCtx;
                  inherit resources;
                  volumeMounts = [
                    {
                      name = "vm-data";
                      mountPath = "/victoria-metrics-data";
                      readOnly = true;
                    }
                  ];
                }
              ];
              volumes = [
                {
                  name = "vm-data";
                  persistentVolumeClaim = {
                    claimName = "vmsingle-victoria-metrics";
                    readOnly = true;
                  };
                }
                {
                  name = "scripts";
                  configMap.name = helperConfigMap;
                }
                {
                  name = "snapshot-auth";
                  secret = {
                    secretName = snapshotAuthSecretName;
                    defaultMode = 256; # 0400
                  };
                }
              ];
            };
          };
        };
      };
    };
  };

  cronJobs.${weeklyName} = {
    metadata = {
      inherit namespace;
      labels = weeklyLabels;
    };
    spec = {
      schedule = "30 4 * * 0";
      timeZone = "UTC";
      concurrencyPolicy = "Forbid";
      startingDeadlineSeconds = 86400;
      successfulJobsHistoryLimit = 3;
      failedJobsHistoryLimit = 3;
      jobTemplate = {
        metadata.labels = weeklyLabels;
        spec = {
          backoffLimit = 6;
          activeDeadlineSeconds = 3600;
          template = {
            metadata = {
              labels = weeklyLabels;
              annotations."checksum/script" = scriptChecksum;
            };
            spec = {
              # HOM-77 PR 3a: platform (Never) for the backup job pods.
              priorityClassName = "platform";
              restartPolicy = "Never";
              automountServiceAccountToken = false;
              # Pure S3 server-side copy; does not need lucius or the TSDB PVC.
              affinity = lunaAffinity;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 65534;
                runAsGroup = 65534;
                seccompProfile.type = "RuntimeDefault";
              };
              initContainers = [
                {
                  name = "bootstrap-weekly";
                  image = pythonImage;
                  imagePullPolicy = "IfNotPresent";
                  command = [
                    "python3"
                    "-u"
                    "/scripts/backup-helper.py"
                    "bootstrap-weekly"
                  ];
                  env = s3Env ++ [
                    {
                      name = "S3_ENDPOINT";
                      value = s3Endpoint;
                    }
                    {
                      name = "S3_BUCKET";
                      value = bucket;
                    }
                  ];
                  securityContext = containerSecCtx;
                  inherit resources;
                  volumeMounts = [
                    {
                      name = "scripts";
                      mountPath = "/scripts";
                      readOnly = true;
                    }
                  ];
                }
                (vmbackupCopyContainer {
                  containerName = "rotate-current-to-previous";
                  origin = "weekly/current";
                  dst = "weekly/previous";
                })
              ];
              containers = [
                (vmbackupCopyContainer {
                  containerName = "snapshot-latest-to-current";
                  origin = "latest";
                  dst = "weekly/current";
                })
              ];
              volumes = [
                {
                  name = "scripts";
                  configMap.name = helperConfigMap;
                }
              ];
            };
          };
        };
      };
    };
  };
}
