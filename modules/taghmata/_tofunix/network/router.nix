# The hAP ax3's identity, the first harmless resource. Its LAN address is in
# ./lan.nix, its LAN DHCP in ./dhcp.nix, its firewall and NAT in ./firewall.nix,
# its services in ./services.nix, its Wi-Fi in ./wifi.nix, its WAN side in
# ./wan.nix; VLANs come later.
{
  resource.routeros_system_identity.hap.name = "hap";
}
