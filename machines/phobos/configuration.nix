# phobos: an RKE2 server (fabricator only, so tainted: control plane and etcd,
# no workloads) as a VM on pve, cerberus's Proxmox host (HOM-214). The third
# etcd failure domain next to a bare-metal node and mars (pve2). Created by
# hand in the Proxmox UI; docs/manual.md "phobos" has its VM settings.
{
  imports = [ ./network.nix ];

  nixpkgs.hostPlatform = "x86_64-linux";
  system.stateVersion = "27.05";
  services.qemuGuest.enable = true;
}
