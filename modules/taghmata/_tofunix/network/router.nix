# The hAP ax3's identity, the first harmless resource. Its LAN DHCP is in
# ./dhcp.nix, its firewall and NAT in ./firewall.nix, its services in
# ./services.nix; VLANs, the WAN side and Wi-Fi come later.
{
  resource.routeros_system_identity.hap.name = "hap";
}
