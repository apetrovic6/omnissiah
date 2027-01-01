{ ... }: {
  nixidy.envs.prod.apps.local-path-provisioner =
    {
      pkgs,
      lib,
      ...
    }:
    let
      version = "v0.0.34";
      local-path-provisioner = pkgs.fetchurl {
        url = "https://raw.githubusercontent.com/rancher/local-path-provisioner/${version}/deploy/local-path-storage.yaml";
        hash = "sha256-+rjW6JM+RPivc5hgP7YxIuTqZJDwr4NUkQjWhkft2ek=";
      };

      namespace = "local-path-storage";

      # `local-path`: Garage-main's data and metadata, on every node's /mnt/storage
      # (the WD SN700). The Garage block census (garage-operator/_block-census.nix)
      # reads this directory per node, so nothing else provisions into it.
      garagePath = "/mnt/storage/garage";

      # `local-path-cnpg` (HOM-138): CNPG data and WAL volumes, on the same SN700
      # as Garage but in their own directory. Only the nodes listed here get a
      # path. There is deliberately no DEFAULT_PATH_FOR_NON_LISTED_NODES entry:
      # mars and lucius have no /mnt/storage, and a default would put Postgres on
      # their root (etcd) disk. A CNPG volume asked for anywhere else fails to
      # provision and the pod stays Pending. The StorageClass's allowedTopologies
      # tells the scheduler the same thing, so it does not pick such a node.
      #
      # Adding a node: give it an SN700-style /mnt/storage mount first, then add
      # it here. If the API server refuses the allowedTopologies change on the
      # existing class, delete the class and let ArgoCD re-create it; bound PVs
      # do not depend on the class object.
      cnpgPath = "/mnt/storage/cnpg";
      cnpgNodes = [
        "terra"
        "luna"
        "sol"
      ];

      # `local-path-restore-test` (HOM-174): the throwaway databases of the
      # restore tests, on lucius's root disk (it has no other, and no etcd).
      # Delete, unlike the two above: they hold copies of real data.
      restoreTestPath = "/var/lib/restore-tests";
      restoreTestNode = "lucius";
    in
    {
      applications.local-path-provisioner = {
        inherit namespace;
        createNamespace = true;

        yamls = [ (builtins.readFile local-path-provisioner) ];

        # The upstream manifest ships no resources (HOM-141): scoring counted
        # the provisioner as 100m/200Mi. KRR 2026-12-13 (78 h of
        # VictoriaMetrics, memory = max + 15 %, CPU = p95): 56Mi / 5m ->
        # 64Mi / 5m. No limits: it provisions every local-path PVC (Garage,
        # CNPG); an OOM kill stalls provisioning. `yamls` are parsed into
        # `resources`, so this merges into the imported Deployment.
        resources.deployments.local-path-provisioner.spec.template.spec.containers.local-path-provisioner.resources.requests =
          {
            cpu = "5m";
            memory = "64Mi";
          };

        # HOM-77: every local-path volume (Garage, CNPG) waits for it.
        resources.deployments.local-path-provisioner.spec.template.spec.priorityClassName =
          "platform-critical";

        resources.storageClasses.local-path = lib.mkForce {
          provisioner = "rancher.io/local-path";
          volumeBindingMode = "WaitForFirstConsumer";
          reclaimPolicy = "Retain";
        };

        # Retain, like local-path and like longhorn-cnpg-strict-local before it.
        # Deleting a PVC (kubectl cnpg destroy, a scale-down) leaves a Released PV
        # and its directory under /mnt/storage/cnpg on the node: the teardown
        # script never runs for a Retain PV, so removing the directory is a manual
        # step (docs/manual.md, "CNPG on local-path"). To switch to Delete, change it
        # here; reclaimPolicy is immutable, so the class has to be deleted and
        # re-created, and PVs that already exist keep the policy they were
        # provisioned with (`kubectl patch pv` changes one).
        resources.storageClasses.local-path-cnpg = {
          provisioner = "rancher.io/local-path";
          volumeBindingMode = "WaitForFirstConsumer";
          reclaimPolicy = "Retain";
          # Fail closed. Without it, a provisioner still running the old
          # single-map config (before the kubelet refreshes the ConfigMap and the
          # 30 s reload tick, or after a config.json that failed to load, which
          # keeps the old one) serves any class from the top-level map, i.e.
          # /mnt/storage/garage. With nodePath, getPathOnNode refuses a config
          # whose node entry lacks /mnt/storage/cnpg, and the claim is retried
          # until the new config is in. Parameters are immutable: this has to be
          # in the class from its first creation.
          parameters.nodePath = cnpgPath;
          allowedTopologies = [
            {
              matchLabelExpressions = [
                {
                  key = "kubernetes.io/hostname";
                  values = cnpgNodes;
                }
              ];
            }
          ];
        };

        # nodePath and allowedTopologies fail closed, as on local-path-cnpg.
        resources.storageClasses.local-path-restore-test = {
          provisioner = "rancher.io/local-path";
          volumeBindingMode = "WaitForFirstConsumer";
          reclaimPolicy = "Delete";
          parameters.nodePath = restoreTestPath;
          allowedTopologies = [
            {
              matchLabelExpressions = [
                {
                  key = "kubernetes.io/hostname";
                  values = [ restoreTestNode ];
                }
              ];
            }
          ];
        };

        resources.configMaps.local-path-config = {
          metadata = { inherit namespace; };
          data = {
            # One path map per StorageClass (`storageClassConfigs`, read in
            # v0.0.34's provisioner.go: pickConfig, canonicalizeConfig). Once it
            # is set, the top-level nodePathMap is ignored (the README asks for
            # it empty; the code does not check), and a class missing from the
            # map fails to provision ("BUG: Got request for unexpected storage
            # class"), so `local-path` is listed here as well.
            # The provisioner re-reads this file while running; no restart.
            "config.json" = lib.mkForce (
              builtins.toJSON {
                nodePathMap = [ ];
                storageClassConfigs = {
                  local-path.nodePathMap = [
                    {
                      node = "DEFAULT_PATH_FOR_NON_LISTED_NODES";
                      paths = [ garagePath ];
                    }
                  ];
                  local-path-cnpg.nodePathMap = map (node: {
                    inherit node;
                    paths = [ cnpgPath ];
                  }) cnpgNodes;
                  local-path-restore-test.nodePathMap = [
                    {
                      node = restoreTestNode;
                      paths = [ restoreTestPath ];
                    }
                  ];
                };
              }
            );
            "setup" = lib.mkForce ''
              #!/bin/sh
              set -eu
              mkdir -m 0777 -p "$VOL_DIR"
            '';
            "teardown" = lib.mkForce ''
              #!/bin/sh
              set -eu
              rm -rf "$VOL_DIR"
            '';
            "helperPod.yaml" = lib.mkForce ''
              apiVersion: v1
              kind: Pod
              metadata:
                name: helper-pod
              spec:
                priorityClassName: system-node-critical
                tolerations:
                  - key: node.kubernetes.io/disk-pressure
                    operator: Exists
                    effect: NoSchedule
                containers:
                  - name: helper-pod
                    image: busybox
                    imagePullPolicy: IfNotPresent
            '';
          };
        };
      };
    };
}
