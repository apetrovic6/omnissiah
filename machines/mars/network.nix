# A static address through networkd, matched by MAC (as ryza and lucius).
#
# mars used DHCP on ens18 (the facter hardware config's per-interface DHCP)
# with no router reservation, so on 2026-12-12 a reboot leased .167 instead
# of .44: etcd's peer URL, the kubelet's node IP and every SSH target broke.
# The address is mars's entry in modules/cartographa/_chart.nix. Matched by
# the VM's MAC, not by name: mars is an i440fx VM (`ens18`), and new PCI
# devices or the move to titan (HOM-209) may rename the NIC.
{ self, lib, ... }:
{
  networking.networkmanager.enable = lib.mkForce false;
  networking.useDHCP = lib.mkForce false;
  networking.useNetworkd = true;

  # Sorts before the hardware config's 40-ens18.network; networkd applies the
  # first file that matches.
  systemd.network.networks."10-lan" = {
    matchConfig.MACAddress = self.lib.hosts.mars.mac;
    address = [ "${self.lib.hosts.mars.ip}/24" ];
    gateway = [ self.lib.lan.gateway ];
    # The LAN's Blocky resolvers (split-horizon names must resolve to the LAN).
    dns = self.lib.lan.resolvers;
    linkConfig.RequiredForOnline = "routable";
  };

  services.resolved.settings.Resolve.FallbackDNS = [ ];
}
