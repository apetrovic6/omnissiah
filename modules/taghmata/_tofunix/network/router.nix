# The hAP ax3's identity, the first harmless resource. Its LAN DHCP is in
# ./dhcp.nix; VLANs, the WAN side, Wi-Fi and the firewall come later.
{
  resource.routeros_system_identity.hap.name = "hap";
}
