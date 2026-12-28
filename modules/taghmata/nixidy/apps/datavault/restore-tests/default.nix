# Weekly CNPG restore tests (HOM-174): each database in ./_databases.nix is
# restored from garage-backup into a throwaway Cluster on lucius, checked and
# deleted. docs/manual.md "CNPG restore tests (HOM-174)".
#
# What keeps the backups safe, strongest first:
# - the S3 keys here are read-only and don't own their bucket;
# - the throwaway has no `spec.plugins`, so CNPG loads no WAL archiver and the
#   Barman sidecar enforces no retention, and no `spec.backup`;
# - the ObjectStores here have no retentionPolicy, which is why they don't use
#   templates.garageObjectStore (it defaults to 30d).
#
# One CronJob per database, so that its status.lastSuccessfulTime is the date of
# the last verified restore. Nothing else has to keep state.
{ ... }: {
  nixidy.envs.prod.apps.restore-tests =
    {
      config,
      lib,
      cartographa,
      ...
    }:
    let
      namespace = "restore-tests";
      storageClass = "local-path-restore-test";
      serviceAccount = "cnpg-restore-test";
      runnerLabels."app.kubernetes.io/name" = "cnpg-restore-test";
      # The digest of .#cnpg-restore-test-image. Push the image before changing it.
      image = "zot.${config.noosphere.domain}/homelab/cnpg-restore-test@sha256:76cf796a436c3b0f18c7a1008c4348921b7fce2e800965783d806bb78eff873c";
      barmanPlugin = "barman-cloud.cloudnative-pg.io";

      inherit (import ./_databases.nix) tests exempt;

      pool = import ../../_pve2-pool.nix;
      # Lucius and nowhere else: the other workers hold the real databases.
      nodeSelector."kubernetes.io/hostname" = "lucius";

      # What a test takes over from the real Cluster, so it follows its bumps.
      sourceOf =
        test:
        let
          inherit (config.applications.${test.application}) resources;
          cluster = resources.clusters.${test.cluster};
          plugin =
            lib.findFirst (p: p.name == barmanPlugin)
              (throw "restore-tests: ${test.cluster} has no ${barmanPlugin} plugin, so no backup to restore")
              cluster.spec.plugins;
          store = resources.objectStores.${plugin.parameters.barmanObjectName}.spec.configuration;
        in
        {
          inherit (cluster.spec) imageName;
          inherit (cluster.spec.postgresql) parameters;
          inherit (store) destinationPath endpointURL;
          serverName = plugin.parameters.serverName or test.cluster;
          bucket = builtins.head (builtins.match "s3://([^/]+)/.*" store.destinationPath);
        };

      # Kept free for kubelet and containerd on lucius's 98G root disk: below 15%
      # kubelet starts to delete images, below 5% (modules/taghmata/rke2/kubelet.nix)
      # it evicts pods.
      reserveGiB = 15;
      wantedGiB = test: 2 * (2 * test.volumeGiB) + reserveGiB;
      lowDisk = lib.filterAttrs (_: test: test.minFreeGiB < wantedGiB test) tests;

      throwaway = name: "rt-${name}";
      job = name: "restore-test-${name}";
      s3Secret = name: "${job name}-s3";

      clusterFor =
        name: test:
        let
          source = sourceOf test;
          size = "${toString test.volumeGiB}Gi";
        in
        {
          apiVersion = "postgresql.cnpg.io/v1";
          kind = "Cluster";
          metadata = {
            name = throwaway name;
            inherit namespace;
          };
          spec = {
            inherit (source) imageName;
            instances = 1;
            enablePDB = false;
            # The checks log in as postgres; the password dies with the Cluster.
            enableSuperuserAccess = true;
            priorityClassName = "best-effort-apps";
            affinity = {
              enablePodAntiAffinity = false;
              inherit nodeSelector;
              inherit (pool) tolerations;
            };
            # Recovery needs max_connections and friends at least as high as the
            # source had them; shared_buffers is free to be small.
            postgresql.parameters = source.parameters // {
              shared_buffers = "128MB";
            };
            resources = {
              requests = {
                cpu = "50m";
                memory = "256Mi";
              };
              limits.memory = "768Mi";
            };
            storage = { inherit storageClass size; };
            walStorage = { inherit storageClass size; };
            monitoring.enablePodMonitor = false;
            bootstrap.recovery.source = "origin";
            externalClusters = [
              {
                name = "origin";
                plugin = {
                  name = barmanPlugin;
                  parameters = {
                    barmanObjectName = name;
                    inherit (source) serverName;
                  };
                };
              }
            ];
          };
        };

      # Every CNPG Cluster in the render. Not our own app (it would recurse), and
      # not victoria-metrics, which reads every app including this one and has
      # no database.
      clusters =
        lib.concatMap
          (
            app:
            map (obj: "${obj.metadata.namespace}/${obj.metadata.name}") (
              lib.filter (
                obj: obj.kind or null == "Cluster" && obj.apiVersion or null == "postgresql.cnpg.io/v1"
              ) config.applications.${app}.objects
            )
          )
          (
            lib.subtractLists [
              "restore-tests"
              "victoria-metrics"
            ] (builtins.attrNames config.applications)
          );
      tested = lib.mapAttrsToList (
        _: test:
        "${
          config.applications.${test.application}.resources.clusters.${test.cluster}.metadata.namespace
        }/${test.cluster}"
      ) tests;
      covered = tested ++ builtins.attrNames exempt;
      uncovered = lib.subtractLists covered clusters;
      stale = lib.subtractLists clusters covered;
      both = lib.intersectLists tested (builtins.attrNames exempt);

      tcp = port: {
        protocol = "TCP";
        inherit port;
      };
      inNamespace = ns: { namespaceSelector.matchLabels."kubernetes.io/metadata.name" = ns; };
      instances.matchExpressions = [
        {
          key = "cnpg.io/cluster";
          operator = "Exists";
        }
      ];
      toDns = {
        to = [
          (inNamespace "kube-system" // { podSelector.matchLabels.k8s-app = "kube-dns"; })
        ];
        ports = [
          {
            protocol = "UDP";
            port = 53;
          }
          (tcp 53)
        ];
      };
      # The Service's endpoints: policies match after the Service's DNAT.
      machines = (import ../../../../../../inventory/machines.nix { }).inventory.machines;
      apiServers = lib.filter (name: lib.elem "fabricator" (machines.${name}.tags or [ ])) (
        builtins.attrNames machines
      );
      toApiServer = {
        to = map (name: { ipBlock.cidr = "${cartographa.hosts.${name}.ip}/32"; }) apiServers;
        ports = [ (tcp 6443) ];
      };

      containerSecurity = {
        allowPrivilegeEscalation = false;
        readOnlyRootFilesystem = true;
        capabilities.drop = [ "ALL" ];
      };
      labelEnv = name: label: {
        inherit name;
        valueFrom.fieldRef.fieldPath = "metadata.labels['${label}']";
      };
    in
    {
      nixidy.assertions = [
        {
          assertion = uncovered == [ ];
          message = "restore-tests: no restore test and no exemption for ${lib.concatStringsSep ", " uncovered}; add them to apps/datavault/restore-tests/_databases.nix";
        }
        {
          assertion = stale == [ ] && both == [ ];
          message = "restore-tests: _databases.nix names Clusters that don't exist (${lib.concatStringsSep ", " stale}) or that are both tested and exempt (${lib.concatStringsSep ", " both})";
        }
        {
          assertion = lib.all (
            key: lib.all (p: p.read && !(p.write or false) && !(p.owner or false)) key.spec.bucketPermissions
          ) (builtins.attrValues config.applications.restore-tests.resources.garageKeys);
          message = "restore-tests: every key here must be read-only and must not own its bucket";
        }
        {
          assertion = lib.all (store: (store.spec.retentionPolicy or null) == null) (
            builtins.attrValues config.applications.restore-tests.resources.objectStores
          );
          message = "restore-tests: an ObjectStore here must not have a retentionPolicy";
        }
        {
          assertion = lowDisk == { };
          message = "restore-tests: minFreeGiB is too low, twice both volumes plus ${toString reserveGiB} GiB is needed: ${
            lib.concatStringsSep ", " (
              lib.mapAttrsToList (name: test: "${name} needs ${toString (wantedGiB test)}") lowDisk
            )
          }";
        }
      ];

      # The keys below live here and use buckets their apps own. Not through
      # garage.keys, which would declare each bucket a second time.
      applications.garage-operator.resources.garageReferenceGrants."garagekeys-from-${namespace}" = {
        metadata.namespace = "garage-operator";
        spec = {
          from = [
            {
              kind = "GarageKey";
              inherit namespace;
            }
          ];
          to = [
            {
              kind = "GarageCluster";
              name = "garage-backup";
            }
          ]
          ++ lib.mapAttrsToList (_: test: {
            kind = "GarageBucket";
            name = (sourceOf test).bucket;
          }) tests;
        };
      };

      applications.restore-tests = {
        inherit namespace;
        createNamespace = true;
        # The first sync fails until garage-operator has synced the grant above:
        # its webhook refuses the keys.
        syncPolicy.retry = {
          limit = 5;
          backoff = {
            duration = "30s";
            factor = 2;
            maxDuration = "5m";
          };
        };

        resources = {
          namespaces.${namespace}.metadata.labels."pod-security.kubernetes.io/enforce" = "restricted";

          # One throwaway at a time, whether scheduled or started by hand.
          resourceQuotas.one-cluster.spec.hard."count/clusters.postgresql.cnpg.io" = "1";

          # Minted by the operator, so there is no import and no fence: losing
          # one of these keys harms nothing.
          garageKeys = lib.mapAttrs' (
            name: test:
            lib.nameValuePair (job name) {
              spec = {
                clusterRef = {
                  name = "garage-backup";
                  namespace = "garage-operator";
                };
                bucketPermissions = [
                  {
                    bucketRef = {
                      name = (sourceOf test).bucket;
                      namespace = "garage-operator";
                    };
                    read = true;
                    write = false;
                    owner = false;
                  }
                ];
                secretTemplate = {
                  name = s3Secret name;
                  accessKeyIdKey = "ACCESS_KEY_ID";
                  secretAccessKeyKey = "SECRET_ACCESS_KEY";
                };
              };
            }
          ) tests;

          objectStores = lib.mapAttrs (
            name: test:
            let
              source = sourceOf test;
            in
            {
              spec = {
                configuration = {
                  inherit (source) destinationPath endpointURL;
                  s3Credentials = {
                    accessKeyId = {
                      name = s3Secret name;
                      key = "ACCESS_KEY_ID";
                    };
                    secretAccessKey = {
                      name = s3Secret name;
                      key = "SECRET_ACCESS_KEY";
                    };
                  };
                };
                instanceSidecarConfiguration = {
                  # As in templates.garageObjectStore.
                  env = lib.mapAttrsToList lib.nameValuePair {
                    AWS_DEFAULT_REGION = "backup";
                    AWS_REQUEST_CHECKSUM_CALCULATION = "when_required";
                    AWS_RESPONSE_CHECKSUM_VALIDATION = "when_required";
                  };
                  resources = {
                    requests = {
                      cpu = "50m";
                      memory = "64Mi";
                    };
                    limits.memory = "512Mi";
                  };
                };
              };
            }
          ) tests;

          serviceAccounts.${serviceAccount}.automountServiceAccountToken = false;

          roles.${serviceAccount}.rules = [
            {
              # `create` can't be limited by name.
              apiGroups = [ "postgresql.cnpg.io" ];
              resources = [ "clusters" ];
              verbs = [ "create" ];
            }
            {
              apiGroups = [ "postgresql.cnpg.io" ];
              resources = [ "clusters" ];
              resourceNames = map throwaway (builtins.attrNames tests);
              verbs = [
                "get"
                "delete"
              ];
            }
            {
              # The throwaway's own password, not the S3 keys.
              apiGroups = [ "" ];
              resources = [ "secrets" ];
              resourceNames = map (name: "${throwaway name}-superuser") (builtins.attrNames tests);
              verbs = [ "get" ];
            }
            {
              apiGroups = [ "" ];
              resources = [ "persistentvolumeclaims" ];
              verbs = [ "list" ];
            }
          ];
          roleBindings.${serviceAccount} = {
            roleRef = {
              apiGroup = "rbac.authorization.k8s.io";
              kind = "Role";
              name = serviceAccount;
            };
            subjects = [
              {
                kind = "ServiceAccount";
                name = serviceAccount;
                inherit namespace;
              }
            ];
          };

          networkPolicies = {
            default-deny.spec = {
              podSelector = { };
              policyTypes = [
                "Ingress"
                "Egress"
              ];
            };
            # The recovery Job's pod and the instance.
            throwaway.spec = {
              podSelector = instances;
              policyTypes = [
                "Ingress"
                "Egress"
              ];
              ingress = [
                {
                  from = [
                    (
                      inNamespace "cnpg-system"
                      // {
                        podSelector.matchLabels."app.kubernetes.io/name" = "cloudnative-pg";
                      }
                    )
                  ];
                  ports = [
                    (tcp 8000)
                    (tcp 5432)
                  ];
                }
                {
                  from = [ { podSelector.matchLabels = runnerLabels; } ];
                  ports = [ (tcp 5432) ];
                }
              ];
              egress = [
                toDns
                toApiServer
                {
                  to = [
                    (
                      inNamespace "garage-operator"
                      // {
                        podSelector.matchLabels."garage.rajsingh.info/cluster" = "garage-backup";
                      }
                    )
                  ];
                  ports = [ (tcp 3900) ];
                }
              ];
            };
            runner.spec = {
              podSelector.matchLabels = runnerLabels;
              policyTypes = [
                "Ingress"
                "Egress"
              ];
              egress = [
                toDns
                toApiServer
                {
                  to = [ { podSelector = instances; } ];
                  ports = [ (tcp 5432) ];
                }
              ];
            };
          };

          configMaps = lib.mapAttrs' (
            name: test:
            lib.nameValuePair (job name) {
              data."test.json" = builtins.toJSON {
                cluster = clusterFor name test;
                database = test.database or "app";
                # As CNPGBackupTooOld.
                backupMaxAgeHours = 36;
                inherit (test) minFreeGiB minRows newest;
              };
            }
          ) tests;

          cronJobs = lib.mapAttrs' (
            name: test:
            lib.nameValuePair (job name) {
              spec = {
                inherit (test) schedule suspend;
                timeZone = "UTC";
                concurrencyPolicy = "Forbid";
                startingDeadlineSeconds = 3600;
                jobTemplate.spec = {
                  backoffLimit = 0;
                  # The program stops itself after 45 min plus the cleanup.
                  activeDeadlineSeconds = 3600;
                  # The throwaway belongs to the Job: when the Job goes, so does
                  # whatever a crash or a reboot left behind.
                  ttlSecondsAfterFinished = 900;
                  template = {
                    metadata.labels = runnerLabels;
                    spec = {
                      restartPolicy = "Never";
                      serviceAccountName = serviceAccount;
                      # Only the `test` container gets the token, below.
                      automountServiceAccountToken = false;
                      # Time for the cleanup after a SIGTERM.
                      terminationGracePeriodSeconds = 540;
                      priorityClassName = "best-effort-apps";
                      inherit nodeSelector;
                      inherit (pool) tolerations;
                      securityContext = {
                        runAsNonRoot = true;
                        runAsUser = 26;
                        runAsGroup = 26;
                        seccompProfile.type = "RuntimeDefault";
                      };
                      initContainers.install = {
                        inherit image;
                        args = [ "-install=/work" ];
                        securityContext = containerSecurity;
                        resources = {
                          requests = {
                            cpu = "10m";
                            memory = "32Mi";
                          };
                          limits.memory = "128Mi";
                        };
                        volumeMounts."/work".name = "work";
                      };
                      containers.test = {
                        # For psql; the same image the throwaway runs.
                        image = (sourceOf test).imageName;
                        command = [ "/work/cnpg-restore-test" ];
                        args = [
                          "-config=/config/test.json"
                          # An emptyDir is on lucius's root disk, like the volumes
                          # of ${storageClass}: its free space is theirs.
                          "-disk=/work"
                        ];
                        env = [
                          (labelEnv "JOB_NAME" "batch.kubernetes.io/job-name")
                          (labelEnv "JOB_UID" "batch.kubernetes.io/controller-uid")
                        ];
                        securityContext = containerSecurity;
                        resources = {
                          requests = {
                            cpu = "10m";
                            memory = "32Mi";
                          };
                          limits.memory = "128Mi";
                        };
                        volumeMounts = {
                          "/work" = {
                            name = "work";
                            readOnly = true;
                          };
                          "/config" = {
                            name = "config";
                            readOnly = true;
                          };
                          "/var/run/secrets/kubernetes.io/serviceaccount" = {
                            name = "token";
                            readOnly = true;
                          };
                        };
                      };
                      volumes = {
                        work.emptyDir = { };
                        config.configMap.name = job name;
                        token.projected.sources = [
                          {
                            serviceAccountToken = {
                              path = "token";
                              expirationSeconds = 3600;
                            };
                          }
                          {
                            configMap = {
                              name = "kube-root-ca.crt";
                              items = [
                                {
                                  key = "ca.crt";
                                  path = "ca.crt";
                                }
                              ];
                            };
                          }
                          {
                            downwardAPI.items = [
                              {
                                path = "namespace";
                                fieldRef.fieldPath = "metadata.namespace";
                              }
                            ];
                          }
                        ];
                      };
                    };
                  };
                };
              };
            }
          ) tests;
        };
      };
    };
}
