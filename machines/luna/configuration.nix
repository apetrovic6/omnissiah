{ self, ... }: {
  imports = [ self.nixosModules.taghmata-node ];

  # Nothing on luna's own system uses this. FigCraft's pod runs it through
  # nixkube, which fetches it from ncps, and being part of this toplevel is
  # what gets it there: the Machines runs build luna and upload what they
  # built. docs/manual.md "nixkube (HOM-229)".
  system.extraDependencies = [ self.packages.x86_64-linux.figcraft-server ];

  services.imperium.forgejoEphemeral.nodeMemory = 3;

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
