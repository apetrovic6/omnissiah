{
  domain,
  lib,
  namespace,
  offsiteBackup,
  vars,
  ...
}:
let
  hasOffsiteRoKey = builtins.pathExists (
    vars.shared offsiteBackup.generatorName offsiteBackup.generatorName
  );

  # One garage-backup storage pod per machine, enforced by the scheduler.
  #
  # The operator wires spec.affinity straight into the pod template
  # (garagenode_controller.go:1251-1253 -> PodSpecConfig.Affinity ->
  # buildGaragePodSpec, helpers.go:1571). It replaces the storage tier
  # template's affinity wholesale; garage-backup sets none, so nothing is being
  # overridden.
  #
  # required, not preferred: preferred is a hint, and a hint is what we already
  # had. The spread we are fixing happened precisely because nothing prevented a
  # second storage pod from landing on luna when its PVC was provisioned there.
  #
  # The selector matches only this cluster's storage pods - garage-main runs its
  # own three pods on the same three machines and is deliberately out of scope.
  #
  # Safe during a rollout: each pod's local-path metadata PV already pins it to
  # one host, and the operator replaces pods one at a time. When storage-0-0 is
  # deleted, terra and sol are excluded by anti-affinity and luna - the only host
  # its PV can bind to - is free because its own pod is gone.
  storageAntiAffinity = {
    podAntiAffinity = {
      requiredDuringSchedulingIgnoredDuringExecution = [
        {
          topologyKey = "kubernetes.io/hostname";
          labelSelector = {
            matchLabels = {
              "garage.rajsingh.info/cluster" = "garage-backup";
              "garage.rajsingh.info/tier" = "storage";
            };
          };
        }
      ];
    };
  };
in
{
  applications.garage-operator = {
    sopsSecrets = lib.optional hasOffsiteRoKey offsiteBackup.generatorName;

    # Read-only key for off-site CNPG backups (HOM-263). Declared directly
    # rather than through garage.keys so existing GarageBuckets stay owned by
    # their app keys (garage.keys forbids duplicate bucket definitions). Gated
    # on the generated SopsSecret so master evaluates and renders cleanly before
    # `clan vars generate` runs.
    resources.garageKeys.${offsiteBackup.keyName} = lib.mkIf hasOffsiteRoKey {
      metadata = { inherit namespace; };
      spec = {
        clusterRef.name = offsiteBackup.name;
        neverExpires = true;
        bucketPermissions = map (bucketName: {
          bucketRef.name = bucketName;
          read = true;
          write = false;
          owner = false;
        }) offsiteBackup.buckets;
        importKey.secretRef = {
          name = offsiteBackup.importSecret;
          inherit namespace;
        };
      };
    };

    resources.garageClusters.garage-backup = {
      metadata = { inherit namespace; };
      spec = {
        zone = "main";

        # The operator's own default (garagecluster_controller.go
        # defaultGarageImage), pinned here: without it the live v2.3.0, which
        # an old CRD schema default wrote and nothing owns, would never move.
        # 2.6.0 serves the web admin UI on the admin port at /ui/.
        # No downgrade: from Garage 2.5.0 on, a node that has run the newer
        # version must not go back to an older one. Fix forward instead.
        # garage-backup-storage-3 ran this as a one-node canary first.
        image = "dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013";

        storage = {
          replicas = 3;
          # Bulk data blocks stay on the NAS (immutable content-addressed files,
          # NFS handles these fine).
          data = {
            size = "300Gi";
            storageClassName = "synology-nfs";
          };
          # Metadata DB moved to node-local disk. SQLite/LMDB over NFS stalls on
          # fcntl locking / mmap, causing RPC ping timeouts and quorum loss.
          # Garage already replicates metadata across the 3 nodes, so local-path
          # (no extra storage-layer replication) is the right fit.
          metadata = {
            size = "20Gi";
            storageClassName = "local-path";
          };
          # Safe to fsync metadata now that it's on local SSD (crash durability).
          metadataFsync = true;
          metadataAutoSnapshotInterval = "6h";
          # BestEffort before HOM-52 and stalled up to 30% on CPU pressure on
          # 2026-11-30. CNPG WAL archiving and Longhorn-adjacent backups go
          # through it. 14 days per pod: CPU p95 0.034, max 0.73; working set
          # p95 41Mi, max 118Mi. No limits. Applies to the GarageNodes below
          # too: none sets its own spec.resources, which would win.
          resources.requests = {
            cpu = "50m";
            memory = "128Mi";
          };
          # HOM-77. The operator rolls the three storage pods one at a time.
          priorityClassName = "platform-critical";
          # Protect 2/3 quorum during node drains (HOM-77). Reconciled as a
          # separate PDB by garage-operator (including Manual layoutPolicy)
          # without touching StatefulSet templates.
          podDisruptionBudget = {
            enabled = true;
            maxUnavailable = 1;
          };
        };

        database = {
          engine = "sqlite";
        };
        replication = {
          factor = 3;
        };

        admin = {
          bindPort = 3903;
          adminTokenSecretRef = {
            name = "garage-backup-admin-token";
            key = "admin-token";
          };
        };

        network = {
          rpcBindPort = 3901;
          service.type = "ClusterIP";
          rpcSecretRef = {
            name = "garage-backup-rpc-secret";
            key = "rpc-secret";
          };
        };

        # Discovery was first turned off because Garage v2.3.0 with
        # [kubernetes_discovery] is the operator's known rustls-panic combination
        # (DiscoveryCompatible=False / GarageVersionCrashesAtStart; upstream
        # #1416, #1526, #1532, #1536, fixed in v2.4.1). 2.6.0 removes that
        # reason, but discovery stays off because it is dead weight here: it is a
        # garagenodes.deuxfleurs.fr CR round-trip, and the garage pods' ServiceAccount
        # has no RBAC for it, so the 60s publish fails with 403 and the discover
        # half never runs (Garage only runs it in its bootstrap branch). Peering
        # comes from bootstrap_peers + each node's on-disk peer_list cache + the
        # operator's periodic bootstrapCluster/connectNodes nudge, which runs for
        # storage topologies in Auto and Manual alike.
        discovery.kubernetes = {
          enabled = false;
        };

        layoutManagement.autoApply = true;
        # Manual: we own the storage GarageNodes. One-way (the webhook rejects
        # Manual -> Auto). Setting this ejects the three operator-owned nodes by
        # dropping their GarageCluster ownerRef and app.kubernetes.io/managed-by
        # label - no pod, PVC or layout change. It is required because Auto mode
        # can only scale down the highest ordinal, so "keep slot 3, retire the
        # luna duplicate" is not expressible there.
        layoutPolicy = "Manual";

        s3Api = {
          bindPort = 3900;
          region = "backup";
          rootDomain = ".s3.backup.garage.${domain}";
        };
      };
    };

    # The two surviving operator-era nodes, adopted into git.
    #
    # These specs mirror the live objects field-for-field so that ArgoCD adoption
    # is a no-op: with no last-applied annotation on a live object kubectl apply
    # falls back to a two-way merge, which replaces every top-level key it is
    # given and leaves the rest alone - so anything we declare must already match
    # what is there. spec.storage.*.existingClaim in particular must be declared:
    # dropping it would let the operator reach for fresh claims.
    #
    # spec.nodeId is stable for these two (the operator never writes spec.nodeId,
    # it records the discovered ID in status.nodeId) and the webhook treats it as
    # immutable, so mirroring it is safe and keeps the diff empty.
    #
    # tags is the one field deliberately NOT mirrored. The live objects carry
    # cluster:garage-backup/garage-operator and tier:storage, which the operator
    # wrote when Auto mode created them; those prefixes are reserved
    # (operatorManagedNodeLayoutTagPrefixes) and are rejected in user specs. The
    # operator composes the layout role itself - desiredNodeRoleTags discards
    # reserved values from spec.tags and re-adds its own - and reports the result
    # in status.tags, so stripping them from the CR changes nothing in Garage.
    resources.garageNodes."garage-backup-storage-0" = {
      metadata = { inherit namespace; };
      spec = {
        clusterRef.name = "garage-backup";
        zone = "main";
        capacity = "300Gi";
        gateway = false;
        nodeId = "89ecc25cb9e15ebbba8989a48cb0a213f2476c21d9ba87b72de02879cd277714";
        affinity = storageAntiAffinity;
        tags = [ "garage-backup-storage-0-0" ];
        storage = {
          metadata.existingClaim = "metadata-garage-backup-0";
          data.existingClaim = "data-garage-backup-0";
        };
      };
    };

    resources.garageNodes."garage-backup-storage-1" = {
      metadata = { inherit namespace; };
      spec = {
        clusterRef.name = "garage-backup";
        zone = "main";
        capacity = "300Gi";
        gateway = false;
        nodeId = "0b856d9cc98c64a3258df6d4e019377fdc3fde302f6f3c875827f0f4a5a82b3b";
        affinity = storageAntiAffinity;
        tags = [ "garage-backup-storage-1-0" ];
        storage = {
          metadata.existingClaim = "metadata-garage-backup-1";
          data.existingClaim = "data-garage-backup-1";
        };
      };
    };

    # Third storage node, pinned to sol, so the three storage nodes sit one per
    # machine (luna / terra / sol) instead of two on luna. Fresh identity: the
    # operator discovers the Garage node ID from the pod and records it in
    # status.nodeId - it never writes spec.nodeId for user-created nodes.
    # Fresh PVCs on purpose: reusing garage-backup-storage-2's claims for a new
    # identity is rejected by the operator and is not a supported Garage state.
    #
    # Push this only after commit 1a has converged: StorageRolloutReady=True
    # (reason Converged) and status.storageRollout null. The GarageNode webhook
    # refuses a create while the parent cluster is mid-rollout.
    resources.garageNodes."garage-backup-storage-3" = {
      metadata = { inherit namespace; };
      spec = {
        clusterRef.name = "garage-backup";
        zone = "main";
        capacity = "300Gi";
        nodeSelector = {
          "kubernetes.io/hostname" = "sol";
        };
        affinity = storageAntiAffinity;
        # No image of its own: inherits the cluster's. Its 2.6.0 canary
        # override went only after the cluster image had converged (never in
        # the same sync, or the node could briefly resolve to 2.3.0).
        # Pod-name tag only: the operator adds its own ownership/tier tags to the
        # layout role by itself (cluster:<name>/<ns>, cluster-uid, tier:storage,
        # rpc-address), and the webhook rejects user tags carrying those reserved
        # prefixes. This mirrors the debug tag Auto mode put on the other two.
        tags = [ "garage-backup-storage-3-0" ];
        storage = {
          metadata = {
            size = "20Gi";
            storageClassName = "local-path";
          };
          data = {
            size = "300Gi";
            storageClassName = "synology-nfs";
          };
        };
      };
    };

    resources.services.garage-backup-s3-api = {
      metadata = { inherit namespace; };
      spec = {
        type = "ClusterIP";
        selector = {
          "app.kubernetes.io/name" = "garage";
          "app.kubernetes.io/instance" = "garage-backup";
        };
        ports = [
          {
            name = "s3";
            port = 3900;
            targetPort = 3900;
          }
        ];
      };
    };

    resources.services.garage-backup-admin = {
      metadata = {
        inherit namespace;
        labels = {
          "garage-monitoring/cluster" = "garage-backup";
          "garage-monitoring/role" = "admin-metrics";
        };
      };
      spec = {
        type = "ClusterIP";
        selector = {
          "app.kubernetes.io/name" = "garage";
          "app.kubernetes.io/instance" = "garage-backup";
        };
        ports = [
          {
            name = "admin";
            port = 3903;
            targetPort = 3903;
          }
        ];
      };
    };

    resources.ingresses.garage-backup-s3-api = {
      metadata = {
        inherit namespace;
        annotations = {
          "cert-manager.io/cluster-issuer" = "letsencrypt-cloudflare";
        };
      };
      spec = {
        ingressClassName = "traefik";
        rules = [
          {
            host = "s3.backup.garage.${domain}";
            http.paths = [
              {
                path = "/";
                pathType = "Prefix";
                backend.service = {
                  name = "garage-backup-s3-api";
                  port.number = 3900;
                };
              }
            ];
          }
          {
            host = "*.s3.backup.garage.${domain}";
            http.paths = [
              {
                path = "/";
                pathType = "Prefix";
                backend.service = {
                  name = "garage-backup-s3-api";
                  port.number = 3900;
                };
              }
            ];
          }
        ];
        tls = [
          {
            secretName = "garage-backup-s3-tls";
            hosts = [
              "s3.backup.garage.${domain}"
              "*.s3.backup.garage.${domain}"
            ];
          }
        ];
      };
    };
  };
}
