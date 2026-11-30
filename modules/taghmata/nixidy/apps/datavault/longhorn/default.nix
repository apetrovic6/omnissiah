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
            glance = {
              name = "Longhorn";
              icon = "di:longhorn";
              url = "https://${url}";
              description = "Distributed network storage";
              id = "longhorn";
              parent = "longhorn";
              category = "storage";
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
