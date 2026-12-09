{ lib, ... }:
let
  inherit (lib) mkOption types;
  barmanPluginName = "barman-cloud.cloudnative-pg.io";
  defaultStorageClass = "longhorn-cnpg-strict-local";
  defaultStorageSize = "1Gi";

  # Optional spec fields left out of the Cluster when null.
  nullableSpecFields = [
    "resources"
    "failoverDelay"
    "smartShutdownTimeout"
    "primaryUpdateMethod"
    "probes"
  ];

  # Byte counts for the eval-time version of CNPG's admission check, which
  # rejects a Cluster whose memory request is below shared_buffers (#126 got
  # through render and review and only failed at the webhook). Both parsers
  # return null for a form they do not know; once a memory request is set,
  # the check below refuses such a form instead of skipping it, so a value it
  # cannot compare never reaches the webhook unchecked. Every value in the repo
  # is an integer form. Not mirrored: the webhook also accepts shared_buffers
  # up to a hugepages request (none are used here).
  #
  # shared_buffers the way the webhook reads it (internal/webhook/v1/
  # cluster_webhook.go parsePostgresQuantityValue, v1.30.2): a bare number is
  # MB, and kB/MB/GB/TB are binary units.
  postgresBytes =
    value:
    let
      m = builtins.match "([0-9]+) ?(B|kB|MB|GB|TB)?" value;
      unit = if m == null then null else builtins.elemAt m 1;
      factor = {
        B = 1;
        kB = 1024;
        MB = 1024 * 1024;
        GB = 1024 * 1024 * 1024;
        TB = 1024 * 1024 * 1024 * 1024;
      };
    in
    if m == null then
      null
    else
      lib.toInt (builtins.elemAt m 0) * factor.${if unit == null then "MB" else unit};

  # A Kubernetes memory quantity in its integer forms.
  quantityBytes =
    value:
    let
      m = builtins.match "([0-9]+)(Ki|Mi|Gi|Ti|k|M|G|T)?" value;
      unit = if m == null then null else builtins.elemAt m 1;
      factor = {
        Ki = 1024;
        Mi = 1024 * 1024;
        Gi = 1024 * 1024 * 1024;
        Ti = 1024 * 1024 * 1024 * 1024;
        k = 1000;
        M = 1000 * 1000;
        G = 1000 * 1000 * 1000;
        T = 1000 * 1000 * 1000 * 1000;
      };
    in
    if m == null then
      null
    else
      lib.toInt (builtins.elemAt m 0) * (if unit == null then 1 else factor.${unit});
in
{
  templates.cnpg-database-cluster = {
    options = {
      overrideObjectStore = mkOption {
        type = types.str;
        default = "";
        description = "Barman object store for the cluster";
      };

      cluster = {
        annotations = mkOption {
          type = types.nullOr types.attrs;
          default = {
            "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
            # NOTE: never use argocd.argoproj.io/hook: PreSync on stateful
            # cluster resources - ArgoCD deletes+recreates hook resources on
            # every sync (BeforeHookCreation), wiping the database.
          };
          description = "Cluster Annotations.";
        };

        spec = {
          imageName = mkOption {
            type = types.str;
            default = "ghcr.io/cloudnative-pg/postgresql:18.1-minimal-trixie";
            description = "PostgreSQL image to use for the cluster.";
          };

          primaryUpdateStrategy = mkOption {
            type = types.str;
            default = "unsupervised";
            description = "Update strategy.";
          };

          instances = mkOption {
            type = types.int;
            default = 3;
            description = "Number of Postgres instances";
          };

          storage = {
            storageClass = mkOption {
              type = types.str;
              default = defaultStorageClass;
              description = "Storage class for the cluster";
            };

            size = mkOption {
              type = types.str;
              default = defaultStorageSize;
              description = "Storage size.";
            };
          };

          walStorage = {
            storageClass = mkOption {
              type = types.str;
              default = defaultStorageClass;
              description = "Storage class for the cluster";
            };

            size = mkOption {
              type = types.str;
              default = defaultStorageSize;
              description = "Storage size.";
            };
          };

          bootstrap.recovery = {
            source = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Recovery source for the cluster";
            };

            backupID = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Barman backup ID to recover from (e.g. 20260924T000203). Defaults to the latest backup.";
            };

            targetTime = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "PITR target time, ISO 8601 with timezone (e.g. 2026-09-24 16:35:00+00).";
            };
          };

          externalClusters = mkOption {
            type = types.nullOr (
              types.listOf (
                types.submodule (
                  { ... }: {
                    options = {
                      name = mkOption {
                        type = types.str;
                        default = "origin";
                      };

                      plugin = mkOption {
                        # single plugin object
                        type = types.submodule (
                          { ... }: {
                            options = {
                              name = mkOption {
                                type = types.str;
                                default = barmanPluginName;
                                description = "Name of the plugin";
                              };

                              parameters = mkOption {
                                # single parameters object
                                type = types.submodule (
                                  { ... }: {
                                    options = {
                                      barmanObjectName = mkOption {
                                        type = types.str;
                                        default = "";
                                      };
                                      serverName = mkOption {
                                        type = types.str;
                                        default = "";
                                      };
                                    };
                                  }
                                );

                                default = { }; # allows omitting parameters entirely
                              };
                            };
                          }
                        );

                        default = { }; # allows omitting plugin entirely
                      };
                    };
                  }
                )
              )
            );

            default = null;
          };
          plugins = mkOption {
            type = types.listOf (
              types.submodule (
                { ... }: {
                  options = {
                    name = mkOption {
                      type = types.str;
                      default = barmanPluginName;
                      example = barmanPluginName;
                    };

                    isWALArchiver = mkOption {
                      type = types.bool;
                      default = false;
                    };

                    parameters = mkOption {
                      type = types.attrsOf (
                        types.oneOf [
                          types.str
                          types.int
                          types.float
                        ]
                      );

                      default = {
                        barmanObjectName = "";
                      };
                      example = {
                        barmanObjectName = "my-object-store";
                      };
                    };
                  };
                }
              )
            );
          };

          extraPlugins = mkOption {
            default = [ ];
            type = types.listOf (
              types.submodule (
                { ... }: {
                  options = {
                    name = mkOption {
                      type = types.str;
                      default = barmanPluginName;
                      example = barmanPluginName;
                    };

                    isWalArchiver = mkOption {
                      type = types.bool;
                      default = false;
                    };

                    parameters = mkOption {
                      type = types.attrsOf (
                        types.oneOf [
                          types.str
                          types.int
                          types.float
                        ]
                      );

                      default = {
                        barmanObjectName = "";
                      };
                      example = {
                        barmanObjectName = "my-object-store";
                      };
                    };
                  };
                }
              )
            );
          };

          # Setting this replaces the whole default set: restate all three.
          #
          # shared_buffers was 1GB until 2026-12-01; the databases are 7-166 MB
          # (ncps 482 MB sets its own), and CNPG's webhook wants the memory
          # request >= shared_buffers, so 1GB would force a 1Gi+ request on
          # every instance once they get requests. A change restarts every
          # instance of the cluster. max_connections stays at 200: lowering it
          # is hot-standby-sensitive and saves nothing at these sizes.
          postgresql.parameters = mkOption {
            type = types.attrs;
            default = {
              shared_buffers = "128MB";
              max_connections = "200";
              log_statement = "ddl";
            };
          };

          managed.roles = mkOption {
            type = types.nullOr (
              types.listOf (
                types.submodule (
                  { ... }: {
                    options = {
                      name = mkOption {
                        type = types.str;
                        default = "";
                        description = "DB User";
                      };

                      ensure = mkOption {
                        type = types.enum [
                          "present"
                          "absent"
                        ];
                      };
                      comment = mkOption {
                        type = types.str;
                        default = "";
                      };
                      login = mkOption {
                        type = types.bool;
                        default = false;
                      };
                      superuser = mkOption {
                        type = types.bool;
                        default = false;
                      };
                      passwordSecret.name = mkOption {
                        type = types.str;
                        default = "";
                      };
                    };
                  }
                )
              )
            );
            default = null;
            description = "Add a list of users.";
          };

          monitoring.enablePodMonitor = mkOption {
            type = types.bool;
            default = true;
            description = "Enable pod monitoring";
          };

          # Availability settings (HOM-32, HOM-52). All default to null, which
          # leaves the field out of the Cluster, so CNPG's own defaults apply and
          # clusters that do not set them render unchanged.
          resources = mkOption {
            type = types.nullOr (types.attrsOf types.anything);
            default = null;
            example = {
              requests = {
                cpu = "100m";
                memory = "384Mi";
              };
              limits.memory = "1Gi";
            };
            description = ''
              Requests and limits for every instance pod. CNPG's admission webhook
              rejects a memory request below shared_buffers; the template checks
              that at evaluation time, and that the request is not above the
              memory limit. Use integer quantities (384Mi, 1Gi): other forms fail
              the check. A direct resources.clusters.<name>.spec.resources
              override bypasses it, so set resources here. Leave out CPU limits:
              throttling starves the instance on purpose.
            '';
          };

          failoverDelay = mkOption {
            type = types.nullOr types.int;
            default = null;
            description = "Seconds the operator waits after a primary failure is detected before failing over.";
          };

          smartShutdownTimeout = mkOption {
            type = types.nullOr types.int;
            default = null;
            description = ''
              Seconds of smart shutdown (waiting for clients to disconnect) before
              the instance manager switches to a fast shutdown. CNPG's default is 180.
            '';
          };

          primaryUpdateMethod = mkOption {
            type = types.nullOr (
              types.enum [
                "restart"
                "switchover"
              ]
            );
            default = null;
            description = "How a rolling update replaces the primary. CNPG's default is restart.";
          };

          probes = mkOption {
            type = types.nullOr (types.attrsOf types.anything);
            default = null;
            example = {
              liveness = {
                periodSeconds = 10;
                timeoutSeconds = 10;
                failureThreshold = 6;
              };
            };
            description = "Probe overrides (spec.probes).";
          };
        };
      };

      namespace = mkOption {
        type = types.str;
        default = "";
        description = "Namespace for the DB deployment";
      };

      # HOM-138 moves clusters one at a time from longhorn-cnpg-strict-local to
      # local-path-cnpg. One option for both volumes, so a cluster cannot end up
      # with its data on one class and its WAL on the other.
      storageClass = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "local-path-cnpg";
        description = ''
          Storage class for both the data and the WAL volume. When set it
          overrides cluster.spec.storage.storageClass and
          cluster.spec.walStorage.storageClass; null keeps those (both default to
          ${defaultStorageClass}). Changing it on a running cluster only affects
          PVCs created afterwards: existing instances keep their volumes until
          they are destroyed and re-cloned (README, "CNPG on local-path").
        '';
      };

      databases = mkOption {
        type = types.listOf (
          types.submodule (
            { ... }: {
              options = {
                name = mkOption {
                  type = types.str;
                  default = "";
                  description = "Name of the DB";
                };

                metadata.annotations = mkOption {
                  type = types.attrs;
                  default = {
                    "argocd.argoproj.io/sync-options" = "Prune=false";
                  };
                  description = "Annotations for the database declarations";
                };

                spec = {
                  name = mkOption {
                    type = types.str;
                    default = "";
                    description = "User name";
                  };
                  owner = mkOption {
                    type = types.str;
                    default = "";
                    description = "Owner of the database.";
                  };
                  cluster.name = mkOption {
                    type = types.str;
                    default = "";
                    description = "Name of the cluster the database belongs to.";
                  };
                };
              };
            }
          )
        );
      };

      backups = {
        scheduledBackups = mkOption {
          type = types.listOf (
            types.submodule (
              { ... }: {
                options = {
                  metadata.namespace = mkOption {
                    type = types.str;
                    default = "";
                    description = "Namespace for the scheduled backup";
                  };

                  spec = mkOption {
                    type = types.submodule (
                      { ... }: {
                        options = {
                          schedule = mkOption {
                            type = types.str;
                            default = "0 2 0 * * *";
                            description = "Cron job schedule that will backup the cluster in the given schedule";
                          };

                          method = mkOption {
                            type = types.str;
                            default = "plugin";
                          };
                          backupOwnerReference = mkOption {
                            type = types.str;
                            default = "self";
                            description = "Owner of the deployment";
                          };
                          cluster.name = mkOption {
                            type = types.str;
                            default = "";
                          };
                          pluginConfiguration.name = mkOption {
                            type = types.str;
                            default = barmanPluginName;
                          };
                          immediate = mkOption {
                            type = types.bool;
                            default = false;
                            description = "Whether to trigger an immediate backup";
                          };
                        };
                      }
                    );
                  };
                };
              }
            )
          );
        };

        onDemandBackups = mkOption {
          type = types.listOf (
            types.submodule (
              { ... }: {
                options = {
                  spec = {
                    method = mkOption {
                      type = types.str;
                      default = "plugin";
                    };
                    cluster.name = mkOption {
                      type = types.str;
                      default = "";
                    };
                    pluginConfiguration.name = mkOption {
                      type = types.str;
                      default = barmanPluginName;
                    };
                  };
                };
              }
            )
          );
        };
      };
    };

    output =
      {
        name,
        config,
        ...
      }:
      let
        cfg = config;
      in
      {
        clusters."pg-${name}" = {
          metadata = {
            namespace = cfg.namespace;
            annotations = cfg.cluster.annotations;
            # Labels that will be inherited by the PodMonitor
            labels = {
              release = "kube-prometheus-stack";
            };
          };
          spec =
            let
              baseSpec = cfg.cluster.spec;
              basePlugins = baseSpec.plugins or [ ];
              extraPlugins = baseSpec.extraPlugins or [ ];

              recoveryCfg = cfg.cluster.spec.bootstrap.recovery;

              # bootstrap is always rebuilt below from the typed recovery options
              # Remove managed if roles is not set
              attrsToRemove = [
                "extraPlugins"
                "bootstrap"
              ]
              ++ lib.optional (cfg.cluster.spec.managed.roles == null) "managed"
              ++ lib.filter (field: baseSpec.${field} == null) nullableSpecFields;

              where = "templates.cnpg-database-cluster.${name}";
              sharedBuffers = baseSpec.postgresql.parameters.shared_buffers or null;
              memoryRequest =
                if baseSpec.resources == null then null else baseSpec.resources.requests.memory or null;
              memoryLimit = if baseSpec.resources == null then null else baseSpec.resources.limits.memory or null;
              sharedBuffersBytes = if sharedBuffers == null then null else postgresBytes (toString sharedBuffers);
              memoryRequestBytes = if memoryRequest == null then null else quantityBytes memoryRequest;
              memoryLimitBytes = if memoryLimit == null then null else quantityBytes memoryLimit;

              dataStorageClass =
                if cfg.storageClass != null then cfg.storageClass else baseSpec.storage.storageClass;
              walStorageClass =
                if cfg.storageClass != null then cfg.storageClass else baseSpec.walStorage.storageClass;
              storageSpec =
                if dataStorageClass != walStorageClass then
                  throw "${where}: data (${dataStorageClass}) and WAL (${walStorageClass}) are on different storage classes; set the template's storageClass to move both."
                else
                  {
                    storage = baseSpec.storage // {
                      storageClass = dataStorageClass;
                    };
                    walStorage = baseSpec.walStorage // {
                      storageClass = walStorageClass;
                    };
                  };

              # Without a memory request the webhook has nothing to compare, and
              # neither does this.
              checkedSpec =
                if memoryRequest == null then
                  lib.removeAttrs baseSpec attrsToRemove
                else if memoryRequestBytes == null then
                  throw "${where}: cannot read the memory request \"${memoryRequest}\" to check it against shared_buffers; use an integer quantity such as 384Mi or 1Gi."
                else if sharedBuffers != null && sharedBuffersBytes == null then
                  throw "${where}: cannot read shared_buffers \"${toString sharedBuffers}\" to check it against the memory request; use an integer with B, kB, MB, GB or TB, or a bare number of MB."
                else if memoryLimit != null && memoryLimitBytes == null then
                  throw "${where}: cannot read the memory limit \"${memoryLimit}\" to check it against the request; use an integer quantity such as 1Gi."
                else if sharedBuffersBytes != null && memoryRequestBytes < sharedBuffersBytes then
                  throw ''
                    ${where}: the memory request (${memoryRequest}) is below
                    shared_buffers (${sharedBuffers}). CNPG's admission webhook rejects that Cluster, and ArgoCD
                    would sync the rest of the app and leave it OutOfSync. Raise the request or lower
                    shared_buffers.
                  ''
                else if memoryLimitBytes != null && memoryRequestBytes > memoryLimitBytes then
                  throw "${where}: the memory request (${memoryRequest}) is above the memory limit (${memoryLimit}); the API server rejects that pod spec."
                else
                  lib.removeAttrs baseSpec attrsToRemove;
            in
            checkedSpec
            // storageSpec
            // {
              plugins = basePlugins ++ extraPlugins;

              # Enable backup functionality (required even when using plugins).
              # No retentionPolicy here: with the barman-cloud plugin the CNPG
              # CRD ignores it ("only applicable when using the BarmanObjectStore
              # method"), so retention lives on the ObjectStore instead
              # (templates/garage-object-store.nix, 30d by default). HOM-136.
              backup = {
                target = "prefer-standby";
              };

              monitoring = {
                enablePodMonitor = baseSpec.monitoring.enablePodMonitor;
                # Custom queries from default monitoring configmap
                customQueriesConfigMap = [
                  {
                    name = "cnpg-default-monitoring";
                    key = "queries";
                  }
                ];
                podMonitorMetricRelabelings = [
                  {
                    sourceLabels = [ "cluster" ];
                    targetLabel = "cnpg_cluster";
                    action = "replace";
                  }
                ];
                podMonitorRelabelings = [
                  {
                    sourceLabels = [ "__meta_kubernetes_pod_name" ];
                    targetLabel = "pod";
                    action = "replace";
                  }
                ];
              };
            }
            // lib.optionalAttrs (recoveryCfg.source != null) {
              bootstrap.recovery = {
                source = recoveryCfg.source;
              }
              // lib.optionalAttrs (recoveryCfg.backupID != null || recoveryCfg.targetTime != null) {
                recoveryTarget =
                  lib.optionalAttrs (recoveryCfg.backupID != null) {
                    backupID = recoveryCfg.backupID;
                  }
                  // lib.optionalAttrs (recoveryCfg.targetTime != null) {
                    targetTime = recoveryCfg.targetTime;
                  };
              };
            };
        };

        databases = lib.listToAttrs (
          map (
            db:
            let
              base = lib.removeAttrs db [ "name" ];
            in
            lib.nameValuePair db.name (
              base
              // {
                metadata = (base.metadata or { }) // {
                  namespace = cfg.namespace;
                };
              }
            )
          ) cfg.databases
        );

        scheduledBackups = lib.listToAttrs (
          lib.imap0 (
            i: backup:
            lib.nameValuePair "pg-${name}-scheduled-backup-${toString i}" {
              metadata = {
                namespace = backup.metadata.namespace or cfg.namespace;
              };
              spec = {
                # Ensure method and pluginConfiguration are always set
                method = backup.spec.method or "plugin";
                pluginConfiguration.name = backup.spec.pluginConfiguration.name or barmanPluginName;
              }
              // backup.spec
              // {
                cluster.name = "pg-${name}";
              };
            }
          ) cfg.backups.scheduledBackups
        );

        backups = lib.listToAttrs (
          lib.imap0 (
            i: backup:
            lib.nameValuePair "pg-${name}-on-demand-backup-${toString i}" {
              metadata.namespace = cfg.namespace;
              spec = {
                # Ensure method and pluginConfiguration are always set
                method = backup.spec.method or "plugin";
                cluster.name = "pg-${name}";
                pluginConfiguration.name = backup.spec.pluginConfiguration.name or barmanPluginName;
              };
            }
          ) cfg.backups.onDemandBackups
        );
      };
  };
}
