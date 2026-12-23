# A static address through networkd, matched by MAC, and no NetworkManager
# (as mars, ryza and lucius): no second DHCP client on the NIC, so etcd's peer
# certificate and the outbound source address can never disagree, and a reboot
# can't move the node (docs/manual.md "phobos").
{ self, lib, ... }:
{
  networking.networkmanager.enable = lib.mkForce false;
  networking.useDHCP = lib.mkForce false;
  networking.useNetworkd = true;

  # Sorts before the hardware config's per-interface DHCP file; networkd
  # applies the first file that matches. The MAC is the one set on the VM in
  # pve's Proxmox UI (the VM is not tofunix-managed); cartographa keeps it.
  systemd.network.networks."10-lan" = {
    matchConfig.MACAddress = self.lib.hosts.phobos.mac;
    address = [ "${self.lib.hosts.phobos.ip}/24" ];
    gateway = [ self.lib.lan.gateway ];
    # The LAN's Blocky resolvers (split-horizon names must resolve to the LAN).
    dns = self.lib.lan.resolvers;
    linkConfig.RequiredForOnline = "routable";
  };

  services.resolved.settings.Resolve.FallbackDNS = [ ];
}
