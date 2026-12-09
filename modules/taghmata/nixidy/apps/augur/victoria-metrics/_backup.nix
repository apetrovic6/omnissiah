# Nightly VictoriaMetrics backup CronJob to Garage (`garage-backup`).
#
# Runs at 03:30 UTC on lucius (`concurrencyPolicy: Forbid`) with three sequential
# steps in one pod:
#   1. initContainer `gc-stale-snapshots` (stock Python): removes leftover
#      VMSingle snapshots older than 2h from previously aborted jobs while
#      `Forbid` guarantees no other backup is active.
#   2. initContainer `vmbackup-latest` (`victoriametrics/vmbackup:v1.157.0`, same
#      pinned version as VMSingle): mounts the metrics PVC read-only and performs
#      an incremental backup to `s3://victoria-metrics-backup/latest` with
#      bounded concurrency (2) and bandwidth (20 MiB/s).
#   3. container `weekly-sync-and-prune` (stock Python, stdlib SigV4): verifies
#      `latest/backup_complete.ignore`, creates/verifies a server-side S3
#      CopyObject weekly snapshot under `weekly/<YYYY-Www>/` on Sundays (or on
#      initial shadow run), and prunes older weekly prefixes beyond 2 verified
#      copies (never expiring `latest/`).
{
  lib,
  namespace,
  partOfLabels,
  pythonImage,
  vmVersion,
  luciusAffinity,
  luciusTolerations,
  snapshotAuthSecretName,
  snapshotAuthReady,
}:
let
  name = "victoria-metrics-backup";
  helperConfigMap = "${name}-helper";
  s3SecretName = "${name}-s3-secret-key";
  bucket = name;
  s3Endpoint = "http://garage-backup.garage-operator.svc.cluster.local:3900";
  vmUrl = "http://vmsingle-victoria-metrics.${namespace}.svc.cluster.local:8428";

  labels = partOfLabels // {
    "app.kubernetes.io/name" = name;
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

  authQuerySuffix = lib.optionalString snapshotAuthReady "?authKey=$(SNAPSHOT_AUTH_KEY)";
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
            metadata.labels = labels;
            spec = {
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
                  ]
                  ++ lib.optionals snapshotAuthReady [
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
                  ]
                  ++ lib.optionals snapshotAuthReady [
                    {
                      name = "snapshot-auth";
                      mountPath = "/etc/vm/snapshot-auth";
                      readOnly = true;
                    }
                  ];
                }
                {
                  name = "vmbackup-latest";
                  image = "victoriametrics/vmbackup:${vmVersion}";
                  imagePullPolicy = "IfNotPresent";
                  args = [
                    "-storageDataPath=/victoria-metrics-data"
                    "-snapshot.createURL=${vmUrl}/snapshot/create${authQuerySuffix}"
                    "-snapshot.deleteURL=${vmUrl}/snapshot/delete${authQuerySuffix}"
                    "-dst=s3://${bucket}/latest"
                    "-customS3Endpoint=${s3Endpoint}"
                    "-s3ForcePathStyle=true"
                    "-concurrency=2"
                    "-maxBytesPerSecond=20MiB"
                    "-loggerFormat=json"
                  ];
                  env =
                    s3Env
                    ++ lib.optionals snapshotAuthReady [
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
              containers = [
                {
                  name = "weekly-sync-and-prune";
                  image = pythonImage;
                  imagePullPolicy = "IfNotPresent";
                  command = [
                    "python3"
                    "-u"
                    "/scripts/backup-helper.py"
                    "post-backup"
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
                    {
                      name = "WEEKLY_KEEP_COUNT";
                      value = "2";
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
              ]
              ++ lib.optionals snapshotAuthReady [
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
}
