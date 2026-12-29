# The repeater as a device: how tofu reaches it, its name, its address.
#
# It is a bridge on the router's LAN and nothing else. defconf's DHCP server
# and client are removed by hand before the first plan (docs/manual.md "Hallway
# repeater (HOM-95)"), and ./check.jq refuses any here: the router is the LAN's
# only DHCP server.
{
  lib,
  lan,
  relic,
  ...
}:
let
  address = lan.accessPoints.hallway;
  prefixLength = lib.last (lib.splitString "/" lan.cidr);

  # The staging address, set by hand beside the router's 192.168.88.1, so that
  # enginseer reaches both over one cable. After the cutover: `address`, then
  # remove 192.168.88.2 by hand.
  managementAddress = "192.168.88.2";
in
{
  reliquary.hallway_secrets = {
    generator = "tofunix-hallway-secret";
    # As for routeros_secrets (../network/conduits.nix): the flake builds
    # before the var exists. A plan needs it.
    sourceFile = "\${path.cwd}/vars/shared/tofunix-hallway-secret/tofunix-hallway-secret/value";
  };

  provider = {
    # Decrypts the relics.
    sops.default = { };

    routeros.default = {
      hosturl = "https://${managementAddress}";
      username = "tofu";
      password = relic "hallway_secrets" "password";
      # The router's CA signed this device's certificate too, for both
      # addresses, so there is no second CA to commit.
      ca_certificate = "${../network/hap-ax3-ca.crt}";
    };
  };

  resource = {
    routeros_system_identity.hallway.name = "hallway";

    routeros_ip_address.lan = {
      address = "${address}/${prefixLength}";
      interface = "bridge";
      comment = "LAN, cartographa lan.accessPoints.hallway";
    };

    # Only for the device itself: its clock and RouterOS updates. What it
    # bridges goes to the router without it.
    routeros_ip_route.default = {
      dst_address = "0.0.0.0/0";
      inherit (lan) gateway;
      comment = "the router";
    };
    routeros_ip_dns.hallway = {
      servers = lan.resolvers;
      allow_remote_requests = false;
    };

    # As on the router.
    routeros_ipv6_settings.hallway.disable_ipv6 = true;
  };
}
