{
  lib,
  pkgs,
  ...
}:
let
  inherit (import ../../modules/cartographa/_chart.nix) hosts lan;
  # pve2's LAN MAC observed at 192.168.1.11. Verify it against the physical
  # igc port before cutting over; do not bring this address up alongside pve2.
  uplinkMac = "48:21:0b:57:c4:08";
  uplink = "lan0";
  uplinkDevice = "sys-subsystem-net-devices-${uplink}.device";
in
{
  networking = {
    networkmanager.enable = lib.mkForce false;
    useDHCP = lib.mkForce false;
    useNetworkd = true;
    nftables.enable = true;
  };
  hardware.facter.detected.dhcp.enable = false;
  services.resolved.settings.Resolve.FallbackDNS = [ ];

  systemd.network = {
    # Incus binds the static IP at startup, not merely when networkd starts.
    wait-online.enable = lib.mkForce true;
    links."10-lan-uplink" = {
      matchConfig = {
        PermanentMACAddress = uplinkMac;
        Type = "ether";
      };
      linkConfig.Name = uplink;
    };
    netdevs."20-br0" = {
      netdevConfig = {
        Name = "br0";
        Kind = "bridge";
        MACAddress = uplinkMac;
      };
      bridgeConfig = {
        STP = false;
        ForwardDelaySec = 0;
      };
    };
    networks."10-lan-uplink" = {
      matchConfig.Name = uplink;
      linkConfig.RequiredForOnline = "no";
      networkConfig = {
        Bridge = "br0";
        ConfigureWithoutCarrier = true;
        LinkLocalAddressing = "no";
        IPv6AcceptRA = false;
      };
    };
    networks."20-br0" = {
      matchConfig.Name = "br0";
      linkConfig.RequiredForOnline = "routable";
      networkConfig.IPv6AcceptRA = false;
      address = [ "${hosts.titan.ip}/24" ];
      gateway = [ lan.gateway ];
      dns = lan.resolvers;
    };
  };

  # HOM-60: the Intel I226-V TX queue can hang under sustained traffic.
  systemd.services.igc-offload-off = {
    description = "Turn off TSO and GSO on the igc uplink";
    wantedBy = [
      "multi-user.target"
      uplinkDevice
    ];
    after = [ uplinkDevice ];
    bindsTo = [ uplinkDevice ];
    path = [ pkgs.ethtool ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      driver=$(basename "$(readlink -f /sys/class/net/${uplink}/device/driver)")
      if [ "$driver" = igc ]; then
        ethtool -K ${uplink} tso off gso off
      fi
    '';
  };
}
