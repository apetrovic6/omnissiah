{ self, ... }: {
  nixidy.envs.prod.apps.longhorn =
    {
      charts,
      config,
      cartographa,
      ...
    }:
    let
      domain = config.noosphere.domain;
      url = "longhorn.${domain}";
    in
    {
      applications.longhorn =
        let
          namespace = "longhorn-system";
        in
        {
          inherit namespace;
          createNamespace = true;

          ingresses.longhorn-ip-root = {
            inherit namespace;
            host = url;
            service = "longhorn-frontend";
            port = 80;
            tlsSecret = "longhorn-tls";
            # The UI has no login of its own and can delete volumes and
            # backups: Pocket ID admins only (apps/pharos/sso). Break-glass,
            # bypassing Traefik and the SSO:
            #   kubectl --context default -n longhorn-system port-forward svc/longhorn-frontend 8080:80
            sso.groups = [ "admin" ];
            glance = {
              name = "Longhorn";
              icon = "di:longhorn";
              url = "https://${url}";
              description = "Distributed network storage";
              id = "longhorn";
              parent = "longhorn";
              category = "platform";
            };
          };

          helm.releases.longhorn = {
            chart = charts.longhorn.longhorn;
            values = {
              longhorn.preUpgradeChecker = {
                jobEnabled = false;
              };
              preUpgradeChecker.upgradeVersionCheck = false;
              image.longhorn = {
                # instanceManager.tag = "v1.11.0-hotfix-1";
                # manager.tag = "v1.11.0-hotfix-1";
              };
              persistence = {
                defaultClassReplicaCount = 2;
                reclaimPolicy = "Retain";
              };
              defaultSettings = {
                storageNetwork = "longhorn-system/longhorn-storage-network";

                # Opt in via node.longhorn.io/create-default-disk. Compute
                # workers like Lucius must not create disks on their root VM volume.
                createDefaultDiskLabeledNodes = true;

                # Was do-nothing (the default). With that, when a node dies a
                # StatefulSet pod on it with a Longhorn volume stays
                # Terminating forever, and a Deployment's replacement pod waits
                # on a volume still attached to the dead node. With this,
                # Longhorn force-deletes those pods so the volume detaches and
                # reattaches on another node from a surviving replica. That
                # needs a second replica: app volumes use the `longhorn` class
                # (2 replicas; gitea-shared-storage 3), but searxng's two
                # volumes have 1, so searxng still waits for the node. CNPG
                # instance pods are owned by their Cluster, not a StatefulSet
                # or Deployment, so this does not touch them; CNPG handles its
                # own failover. Applied through the longhorn-default-setting
                # ConfigMap, which drives the live setting.
                nodeDownPodDeletionPolicy = "delete-both-statefulset-and-deployment-pod";
              };

              # Both were BestEffort (cgroup weight 1, shared with ~150 pods);
              # longhorn-manager stalled up to 36% on CPU pressure while CI
              # slots saturated luna on 2026-11-30 (HOM-52). 14 days:
              # longhorn-manager CPU p95 0.16, max 0.61, working set p95
              # 306Mi, max 508Mi; global-manager CPU p95 0.043, working set
              # max 100Mi. No limits: an OOM-killed manager stalls volume
              # operations on its node. The manager's 150m is just below its
              # p95 on purpose: it is enough for cgroup weight, and the HOM-52
              # node budget (tightest on terra) has no room for more. Redo the
              # budget before raising it. global-manager runs 3 replicas, all
              # on luna today, so its request counts three times there.
              longhornManager.resources.requests = {
                cpu = "150m";
                memory = "384Mi";
              };
              longhornGlobalManager.resources.requests = {
                cpu = "50m";
                memory = "96Mi";
              };

              # Replica counts, HA decision 2026-12-01 (chart default 3 each,
              # UI 2). The CSI sidecars are leader-elected. attacher and
              # provisioner stay at 2 because pods wait on them to start;
              # resize and snapshot can wait for a restarted pod. These are
              # env vars on longhorn-driver-deployer, which applies a count
              # change as an in-place Deployment update; longhorn-manager is
              # not touched.
              #
              # Hard anti-affinity (required, by hostname, per sidecar): with
              # the default soft preset all 12 sidecar pods ran on luna on
              # 2026-12-01, so the second attacher/provisioner protected
              # nothing. It is the chart's only placement knob for the
              # sidecars and covers all four; driver-deployer applies a preset
              # change by deleting and recreating the Deployments, a short gap
              # in attach/provision.
              csi = {
                podAntiAffinityPreset = "hard";
                attacherReplicaCount = 2;
                provisionerReplicaCount = 2;
                resizerReplicaCount = 1;
                snapshotterReplicaCount = 1;
              };
              longhornUI.replicas = 1;
            };
          };

          # The chart's own policy admits only Longhorn pods. Allow both
          # scrapers on the metrics port during the rollback window.
          resources.networkPolicies.longhorn-manager-metrics = {
            metadata.namespace = namespace;
            spec = {
              podSelector.matchLabels.app = "longhorn-manager";
              policyTypes = [ "Ingress" ];
              ingress = [
                {
                  from = [
                    {
                      namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "observability";
                      podSelector.matchLabels."app.kubernetes.io/name" = "prometheus";
                    }
                    {
                      namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "observability";
                      podSelector.matchLabels = {
                        "app.kubernetes.io/name" = "vmagent";
                        "app.kubernetes.io/instance" = "victoria-metrics";
                      };
                    }
                  ];
                  ports = [
                    {
                      protocol = "TCP";
                      port = 9500;
                    }
                  ];
                }
              ];
            };
          };

          # Every other pod Longhorn creates itself (share-manager, engine-image,
          # longhorn-csi-plugin, the CSI sidecars, ui, driver-deployer) has no
          # requests and no chart knob for them in 1.13 (the
          # systemManagedCSIComponentsResourceLimits setting covers only the CSI
          # pods). A namespace default request makes them Burstable when they
          # are next created, which is enough to leave the shared BestEffort
          # slice; their usage is tiny (share-manager CPU p95 <= 0.017).
          #
          # CPU only, on purpose: instance-manager pods already carry a CPU
          # request (guaranteed-instance-manager-cpu), so this LimitRange never
          # touches them, and their spec can never drift from what
          # longhorn-manager expects (a recreated instance manager restarts
          # every engine on its node). No default limit.
          resources.limitRanges.default-cpu-request = {
            metadata.namespace = namespace;
            spec.limits = [
              {
                type = "Container";
                defaultRequest.cpu = "5m";
              }
            ];
          };

          yamls = [
            ''
              apiVersion: k8s.cni.cncf.io/v1
              kind: NetworkAttachmentDefinition
              metadata:
                name: longhorn-storage-network
                namespace: longhorn-system
              spec:
                config: |-
                  {
                    "cniVersion": "0.3.1",
                    "type": "macvlan",
                    "master": "enp2s0",
                    "mode": "bridge",
                    "ipam": {
                      "type": "whereabouts",
                      "range": "10.0.100.0/24"
                    }
                  }
            ''
            ''
              apiVersion: longhorn.io/v1beta2
              kind: BackupTarget
              metadata:
                name: default
                namespace: longhorn-system
              spec:
                backupTargetURL: "nfs://${cartographa.hosts.manjaca}:/volume1/longhorn_backup"
                credentialSecret: ""
                # Kubernetes canonicalises metav1.Duration on write, so "300s" comes
                # back as "5m0s" and Argo CD reports a diff it can never reconcile.
                # Declare the canonical form.
                pollInterval: "5m0s"
            ''
          ];

          # Daily snapshot at 1 AM, keep 7
          resources.longhornRecurringJobs.snapshot-daily = {
            metadata.namespace = namespace;
            spec = {
              task = "snapshot";
              cron = "0 1 * * *";
              retain = 7;
              concurrency = 1;
              groups = [ "default" ];
            };
          };

          # Weekly filesystem trim on Sunday at 3 AM to reclaim freed space
          resources.longhornRecurringJobs.trim-weekly = {
            metadata.namespace = namespace;
            spec = {
              task = "filesystem-trim";
              cron = "0 3 * * 0";
              retain = 0;
              concurrency = 1;
              groups = [ "default" ];
            };
          };

          # Daily backup to NFS at 2 AM, keep 7
          resources.longhornRecurringJobs.backup-daily = {
            metadata.namespace = namespace;
            spec = {
              task = "backup";
              cron = "0 2 * * *";
              retain = 7;
              concurrency = 1;
              groups = [ "default" ];
            };
          };

          resources.storageClasses.longhorn-rec-1 = {
            provisioner = "driver.longhorn.io";
            allowVolumeExpansion = true;
            reclaimPolicy = "Delete";
            parameters = {
              numberOfReplicas = "1";
              staleReplicaTimeout = "2880"; # 48h
              fsType = "ext4";
            };
          };

          resources.storageClasses.longhorn-rec-delete-strict-local = {
            provisioner = "driver.longhorn.io";
            allowVolumeExpansion = true;
            reclaimPolicy = "Delete";
            parameters = {
              numberOfReplicas = "1";
              dataLocality = "strict-local";
              staleReplicaTimeout = "2880"; # 48h
              fsType = "ext4";
            };
          };

          resources.storageClasses.longhorn-cnpg-strict-local = {
            provisioner = "driver.longhorn.io";
            allowVolumeExpansion = true;
            reclaimPolicy = "Retain";
            parameters = {
              numberOfReplicas = "1";
              dataLocality = "strict-local";
              staleReplicaTimeout = "2880"; # 48h
              fsType = "ext4";
            };
          };
        };
    };

  perSystem = { system, ... }: {
    nixidy.crds.definitions.longhorn = {
      chart = self.inputs.nixhelm.chartsDerivations.${system}.longhorn.longhorn;
      namePrefix = "longhorn";
    };
  };
}
