{ self, ... }:
{
  imports = [ self.nixosModules.taghmata-node ];

  services.openssh = {
    enable = true;
    ports = [ 22 ];
    settings = {
      PasswordAuthentication = false;
    };
  };

  # HOM-60: enp1s0 flaps at 2.5 Gb/s (~18-25 link changes a day; 106 link-downs
  # over 21 days). Forced to 1 Gb/s by hand on 2026-12-10 it had none for the
  # ~3 h until the power loss reset it. Keep autonegotiation but advertise only
  # 1000baseT-Full, as `ethtool -s enp1s0 speed 1000 duplex full autoneg on` did.
  #
  # Only the first matching .link file applies, so this one replaces
  # 99-default.link for the NIC: keep its name pinned explicitly. udev applies
  # .link files when the device appears (boot), not on switch.
  systemd.network.links."10-enp1s0-1g" = {
    matchConfig.PermanentMACAddress = self.lib.hosts.sol.mac;
    linkConfig = {
      Name = "enp1s0";
      AutoNegotiation = true;
      Advertise = [ "1000baseT-Full" ];
    };
  };
}
