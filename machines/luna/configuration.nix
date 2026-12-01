{ self, ... }: {
  imports = [ self.nixosModules.taghmata-node ];

  services.imperium.forgejoEphemeral.nodeMemory = 3;

  # No kube-reserved yet: luna's pods' working set was 8.9-9.8 GiB with its
  # slot running (2026-12-01), against a pods limit of 11.39 GiB without it.
  # Set the 1Gi default back once the CNPG, controller and Prometheus trims
  # have brought that under ~9.3 GiB (modules/taghmata/rke2/kubelet.nix).
  services.imperium.taghmata.kubelet.kubeReservedMemory = null;
}
