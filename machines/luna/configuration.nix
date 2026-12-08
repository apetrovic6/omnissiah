{ self, ... }: {
  imports = [ self.nixosModules.taghmata-node ];

  services.imperium.forgejoEphemeral.nodeMemory = 3;
  services.imperium.taghmata.rke2.server.nodeLabels = [ "node.longhorn.io/create-default-disk=true" ];

  # No kube-reserved yet: luna's pods' working set was 8.9-9.8 GiB with its
  # slot running (2026-12-01), against a pods limit of 11.39 GiB without it.
  # Set the 1Gi default back once the CNPG, controller and Prometheus trims
  # have brought that under ~9.3 GiB (modules/taghmata/rke2/kubelet.nix).
  services.imperium.taghmata.kubelet.kubeReservedMemory = null;

  # rke2's default 1Gi request for now: luna carries the most pod requests
  # (9.3 GiB, 2026-12-01), and every request rise is re-admitted at kubelet
  # restart. Drop this (1536Mi) once the CNPG and controller trims have
  # lowered them, and raise kubeReservedMemory in the same restart.
  services.imperium.taghmata.rke2.server.apiserverMemoryRequest = null;
}
