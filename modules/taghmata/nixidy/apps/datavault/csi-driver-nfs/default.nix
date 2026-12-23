{ self, ... }: {
  nixidy.envs.prod.apps.csi-driver-nfs =
    {
      charts,
      cartographa,
      ...
    }:
    let
      namespace = "csi-nfs";
    in
    {
      applications.csi-driver-nfs = {
        inherit namespace;
        createNamespace = true;

        helm.releases.csi-driver-nfs = {
          chart = charts.kubernetes-csi.csi-driver-nfs;
        };
        resources.storageClasses.synology-nfs = {
          provisioner = "nfs.csi.k8s.io";
          reclaimPolicy = "Retain"; # or "Delete"
          volumeBindingMode = "Immediate";
          allowVolumeExpansion = true;

          parameters = {
            server = cartographa.hosts.manjaca.ip;
            share = "/volume1/selfhosted";
            subDir = "\${pvc.metadata.namespace}/\${pvc.metadata.name}/\${pv.metadata.name}";
            # onDelete = "delete"; # delete|retain|archive
            # mountPermissions = "0";
          };

          mountOptions = [
            "proto=tcp"
            "noresvport"
            "nfsvers=4"
          ];
        };
      };
    };

  # The chart comes from nixhelm, pinned to a release (4.13.6). Its default
  # used to be the master dev chart (version 0.0.0, a floating `canary` image
  # that crashlooped csi-nfs-controller) and its 4.13.4 pin had a wrong
  # chartHash, so this app fetched 4.13.4 itself until nixhelm fixed both.
  perSystem = { system, ... }: {
    nixidy.crds.definitions.csi-driver-nfs.chart =
      self.inputs.nixhelm.chartsDerivations.${system}.kubernetes-csi.csi-driver-nfs;
  };
}
