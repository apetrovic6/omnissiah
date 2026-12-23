{ lib, self, ... }:
{
  # Also cover Clan commands that fall back from inventory to NixOS.
  clan.core.networking.targetHost = "root@${self.lib.hosts.lucius.ip}";

  # Networkd alone owns the static LAN link defined by taghmata-node.
  networking = {
    networkmanager.enable = lib.mkForce false;
    useDHCP = lib.mkForce false;
    useNetworkd = true;
  };

  # Match the MAC set on the VM (machines/titan/instances.nix); don't depend
  # on QEMU's PCI naming.
  systemd.network.links."10-lan" = {
    matchConfig = {
      MACAddress = self.lib.hosts.lucius.mac;
      Type = "ether";
    };
    linkConfig.Name = "enp1s0";
  };
}
