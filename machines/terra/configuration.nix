{ self, ... }: {
  imports = [
    self.nixosModules.taghmata-node
    # garage-backup's metadata snapshot into the borg job (HOM-251).
    self.nixosModules.garage-metadata-backup
    # The chosen apps' Longhorn backups into the same job.
    self.nixosModules.longhorn-offsite-backup
  ];

  # No kube-reserved yet: terra's pods' working set was 9.2-9.3 GiB with its
  # slot running (2026-12-01), against a pods limit of 10.39 GiB without it.
  # Set the 1Gi default back once the CNPG, controller and Prometheus trims
  # have brought that under ~8.3 GiB (modules/taghmata/rke2/kubelet.nix).
  services.imperium.taghmata.kubelet.kubeReservedMemory = null;

  # Sets the private key secret for sops secrets operator in the cluster
  noosphere.taghmata.sopsAgeKey.enable = true;

  # Longhorn's trimFilesystem API hardcodes /usr/bin/fstrim, which doesn't
  # exist on NixOS. This symlink makes it available so Longhorn can trim
  # volumes to reclaim freed space from the block device.
  system.activationScripts.fstrim-link = ''
    mkdir -p /usr/bin
    ln -sf /run/current-system/sw/bin/fstrim /usr/bin/fstrim
  '';
}
