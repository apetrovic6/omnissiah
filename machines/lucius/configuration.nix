{
  lib,
  self,
  ...
}:
{
  imports = [
    ./data-disks.nix
    ./disko.nix
    ./network.nix
    self.nixosModules.taghmata-node
  ];

  nixpkgs.hostPlatform = "x86_64-linux";

  # Nothing on lucius's own system uses this. Grafana's init container runs it
  # through nixkube, which fetches it from ncps; being part of this toplevel is
  # what gets it there, as figcraft is on luna. docs/manual.md "nixkube (HOM-229)".
  system.extraDependencies = [ self.packages.x86_64-linux.grafana-victorialogs-plugin-installer ];

  system.stateVersion = "26.05";
  virtualisation.incus.agent.enable = true;
  services.qemuGuest.enable = lib.mkForce false;

  # The single root disk has no dedicated /mnt/storage swap device.
  swapDevices = lib.mkForce [ ];

  # QEMU does not throttle discards. Trim apart from Stygies and Ryza,
  # without catch-up after a reboot (docs/manual.md "Disk limits on pve2").
  services.fstrim.interval = "Sun 04:30";
  systemd.timers.fstrim.timerConfig = {
    Persistent = false;
    RandomizedDelaySec = 0;
    AccuracySec = "1min";
  };

  services.imperium.taghmata.rke2.agent = {
    nodeIP = self.lib.hosts.lucius.ip;
    nodeLabels = [
      "taghmata.omnissiah.uk/node-pool=pve2"
      "node.longhorn.io/create-default-disk=false"
    ];
    nodeTaints = [ "taghmata.omnissiah.uk/node-pool=pve2:NoSchedule" ];
  };
}
