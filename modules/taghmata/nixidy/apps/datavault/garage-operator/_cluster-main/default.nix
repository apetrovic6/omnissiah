{
  domain,
  lib,
  namespace,
  offsiteBackup,
  sccacheCiKey,
  vars,
  ...
}:
let
  inherit (sccacheCiKey)
    bucket
    endpointPrefix
    generatorName
    importSecret
    roGeneratorName
    roImportSecret
    region
    ;
  hasCiKey = builtins.pathExists (vars.shared generatorName generatorName);
  hasCiRoKey = builtins.pathExists (vars.shared roGeneratorName roGeneratorName);
  hasOffsiteRoKey = builtins.pathExists (
    vars.shared offsiteBackup.generatorName offsiteBackup.generatorName
  );

  sccacheLifecycle = [
    {
      # sccache only writes objects it later reads back; without expiry the
      # caches only grow. Expiry counts from upload, not from the last read.
      id = "expire-after-7-days";
      status = "Enabled";
      expirationDays = 7;
      # A killed build can leave multipart uploads that expiration does not
      # cover and that still count against the quota.
      abortIncompleteMultipartUploadDays = 7;
    }
  ];
in
{
  applications.garage-operator = {
    sopsSecrets =
      lib.optional hasCiKey generatorName
      ++ lib.optional hasCiRoKey roGeneratorName
      ++ lib.optional hasOffsiteRoKey offsiteBackup.generatorName;

    # Read-only key for untrusted CI jobs (HOM-65 step 3). Declared directly
    # rather than through garage.keys so the shared module and GarageBucket
    # stay untouched (deleting/moving a GarageBucket deletes the bucket).
    resources.garageKeys."${bucket}-ro" = lib.mkIf hasCiRoKey {
      metadata = { inherit namespace; };
      spec = {
        clusterRef.name = "garage-main";
        bucketPermissions = [
          {
            bucketRef.name = bucket;
            read = true;
            write = false;
            owner = false;
          }
        ];
        importKey.secretRef = {
          name = roImportSecret;
          inherit namespace;
        };
      };
    };

    # Read-only key for off-site backups (HOM-250). Declared directly rather
    # than through garage.keys so existing GarageBuckets stay owned by their
    # app keys (garage.keys forbids duplicate bucket definitions). Gated on
    # the generated SopsSecret so master evaluates and renders cleanly before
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

    resources.garageClusters.garage-main = {
      metadata = { inherit namespace; };
      spec = {
        zone = "main";

        # Same pin and the same no-downgrade rule as garage-backup
        # (_cluster-backup): the operator's default v2.6.0 by digest. Once a
        # node has run 2.6.0 it must not go back to 2.3.0; fix forward.
        # There is no per-node canary here: these GarageNodes belong to the
        # operator (Auto layout), not to git. garage-backup's rollout and
        # soak are the canary.
        image = "dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013";

        storage = {
          replicas = 3;
          data = {
            # Garage's layout capacity per node, not a real limit: local-path
            # neither enforces nor resizes a volume, and the existing nodes
            # keep their claims. Each node's /mnt/storage is a 1.8 TB NVMe
            # shared with other local-path volumes. Bounded caches total about
            # 866 GiB: ncps caps itself at 500G; sccache has 250Gi and
            # sccache-ci 150Gi. Other buckets have no quotas. Check actual
            # free space on those devices before enabling CI cache writes.
            size = "1Ti";
            storageClassName = "local-path";
          };
          metadata = {
            size = "10Gi";
            storageClassName = "local-path";
          };
          # Without fsync Garage runs SQLite with synchronous=OFF, so a power
          # cut can leave a torn DB: the 2026-11-13 outage left sol's node
          # panicking at merkle.rs:207 until db.sqlite was wiped and resynced.
          # Data blocks on local disk need the same treatment, or a block
          # file can survive the cut truncated.
          metadataFsync = true;
          dataFsync = true;
          # Consistent copies kept next to the DB (Garage keeps the newest
          # two) under metadata_dir/snapshots, so a corrupted node can copy
          # the newest one back over db.sqlite instead of a full resync.
          metadataAutoSnapshotInterval = "6h";
          # Without requests the storage pods were BestEffort (cgroup weight
          # 1, shared with ~150 pods) and stalled up to 40% on CPU pressure
          # while CI slots saturated luna on 2026-11-30 (HOM-52). They are on
          # the ncps data path (Garage -> ncps -> Traefik), so the CPU request
          # is above p95 for weight under contention. 14 days per pod: CPU
          # p95 0.12, max 0.95; working set p95 155Mi, max 435Mi. No limits:
          # throttling or an OOM kill would cost a quorum member. The
          # operator copies this onto every per-node StatefulSet and restarts
          # one pod at a time, gated on full cluster health.
          resources.requests = {
            cpu = "200m";
            memory = "256Mi";
          };
          # HOM-77. The operator rolls the three storage pods one at a time.
          priorityClassName = "platform-critical";
          # Protect 2/3 quorum during node drains (HOM-77). Reconciled as a
          # separate PDB by garage-operator without touching StatefulSet templates.
          podDisruptionBudget = {
            enabled = true;
            maxUnavailable = 1;
          };
          # One storage node per machine, required. The nodes already sit on
          # luna, terra and sol, but only because their local-path volumes
          # happen to be pinned there. In Auto mode the operator-owned nodes
          # inherit this from the storage tier, so a rollout puts each pod
          # back on its own machine (where its volumes are) and a new node can
          # never share one. garage-backup sets the same rule per node.
          affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
            {
              topologyKey = "kubernetes.io/hostname";
              labelSelector.matchLabels = {
                "garage.rajsingh.info/cluster" = "garage-main";
                "garage.rajsingh.info/tier" = "storage";
              };
            }
          ];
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
            name = "garage-main-admin-token";
            key = "admin-token";
          };
        };

        network = {
          rpcBindPort = 3901;
          service.type = "ClusterIP";
          rpcSecretRef = {
            name = "garage-main-rpc-secret";
            key = "rpc-secret";
          };
        };

        # Off. It was first turned off because Garage v2.3.0 with
        # [kubernetes_discovery] can panic at start (the operator's
        # DiscoveryCompatible=False / GarageVersionCrashesAtStart). 2.6.0
        # fixes that, but discovery never worked here anyway: the pods'
        # ServiceAccount has no RBAC for it, so it 403'd every minute.
        # Peering comes from the operator's connectNodes.
        discovery.kubernetes = {
          enabled = false;
        };

        layoutManagement.autoApply = true;
        layoutPolicy = "Auto";

        s3Api = {
          bindPort = 3900;
          inherit region;
          rootDomain = ".${endpointPrefix}.${domain}";
        };
      };
    };

    resources.services.garage-s3-api = {
      metadata = { inherit namespace; };
      spec = {
        type = "ClusterIP";
        selector = {
          "app.kubernetes.io/name" = "garage";
          "app.kubernetes.io/instance" = "garage-main";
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

    resources.services.garage-main-admin = {
      metadata = {
        inherit namespace;
        labels = {
          "garage-monitoring/cluster" = "garage-main";
          "garage-monitoring/role" = "admin-metrics";
        };
      };
      spec = {
        type = "ClusterIP";
        selector = {
          "app.kubernetes.io/name" = "garage";
          "app.kubernetes.io/instance" = "garage-main";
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

    resources.ingresses.garage-s3-api = {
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
            host = "s3.main.garage.${domain}";
            http.paths = [
              {
                path = "/";
                pathType = "Prefix";
                backend.service = {
                  name = "garage-s3-api";
                  port.number = 3900;
                };
              }
            ];
          }
          {
            host = "*.s3.main.garage.${domain}";
            http.paths = [
              {
                path = "/";
                pathType = "Prefix";
                backend.service = {
                  name = "garage-s3-api";
                  port.number = 3900;
                };
              }
            ];
          }
        ];
        tls = [
          {
            secretName = "garage-operator-s3-tls";
            hosts = [
              "s3.main.garage.${domain}"
              "*.s3.main.garage.${domain}"
            ];
          }
        ];
      };
    };
  };

  # Buckets for consumers outside the cluster. Their key pair is generated by a
  # clan var and IMPORTED here (the operator reads access-key-id and
  # secret-access-key from the Secret the SopsSecret materialises), so the
  # machine and Garage are fed from one source and nothing is copied by hand.

  # Kaneo's key (also imported) is declared with the app, in
  # apps/cogitator/kaneo.

  # Memos' attachments keep the key once imported from taghmata/reliquary/memos.
  # The key owns the bucket, which is what authorises PutBucketCors: attachment
  # downloads are presigned GETs fetched by the browser cross-origin.
  garage.keys.memos = {
    cluster = "main";
    accessKeyId = "GK82e28d518fbdfe535a43414a";
    secret.namespace = "memos";
  };

  # The OpenTofu state bucket (taghmata/_tofunix). No importSecret yet:
  # `spec.importKey` is immutable on the live CR (v0.10.0) and cut-over is
  # deferred to the HOM-248 rotation of `tofunix-s3-secrets` (HOM-254; see
  # docs/manual.md "Generated secrets (HOM-218)").
  garage.keys.opentofu = {
    cluster = "main";
  };

  # sccache: the shared compile cache for cargo builds that run OUTSIDE the
  # Nix sandbox (the user's workstations and the Forgejo runners' host steps).
  # Nix builds stay with ncps. See modules/rites/sccache.nix.
  garage.keys.sccache = {
    cluster = "main";
    importSecret = "sccache-s3-import";

    # No owner, unlike kaneo/memos: the owner bit is what authorises
    # bucket-admin calls (PutBucketCors for their browser-facing presigned
    # traffic). sccache only ever GETs and PUTs objects. It is still written
    # into the GarageKey as `owner: false`, because the operator defaults it
    # into the list and ArgoCD compares the list whole: left out, the key
    # stays OutOfSync.
    owner = false;

    bucketSpec.sccache = {
      # 250 GiB. maxSize is an int-or-string quantity: the API server stores
      # a bare number as the string "268435456000", so a number here keeps
      # ArgoCD OutOfSync forever. A quantity string round-trips unchanged.
      quotas.maxSize = "250Gi";

      lifecycle.rules = sccacheLifecycle;
    };
  };

  # The dispatcher is the only holder. Do not reconcile either object until
  # SopsSecrets can supply the import, and never grant the workstation bucket.
  garage.keys.${bucket} = lib.mkIf hasCiKey {
    cluster = "main";
    buckets = [ bucket ];
    permissions = {
      read = true;
      write = true;
    };
    owner = false;
    inherit importSecret;
    bucketSpec.${bucket} = {
      quotas.maxSize = "150Gi";
      lifecycle.rules = sccacheLifecycle;
    };
  };
}
