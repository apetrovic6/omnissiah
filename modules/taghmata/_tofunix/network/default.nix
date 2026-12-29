# The OpenTofu configuration of the home network: the MikroTik routers. Built
# into `nix run .#tofunix.network` by ../../tofunix.nix, beside the estate's
# `tofunix`, from the same pinned providers and lock file.
#
#   conduits.nix  the RouterOS provider and the relic it logs in with
#   router.nix    the hAP ax3's identity
#   lan.nix       its LAN address, staged off, and defconf's DHCP client on ether1
#   dhcp.nix      its LAN DHCP from cartographa, staged disabled
#   firewall.nix  its IPv4 firewall and NAT, on defconf's adopted WAN/LAN lists
#   services.nix  its management services, DNS, IPv6 (off), MAC WinBox
#   wan.nix       its internet connection over PPPoE, staged off
#   wifi.nix      its two radios, staged off; name and passphrase from a var
#
# Its own state, not the estate's: the RouterOS provider calls the router
# while it is being configured, so with the router in the estate's state every
# plan of the forges, Pocket ID or the NAS would fail whenever the router was
# unreachable or not set up yet (docs/manual.md "MikroTik routers").
{
  imports = [
    (import ../patterns/encrypted-state.nix "network")
    ../patterns/reliquary.nix
    # `importBlocks`, the only writer of `final.import` (./firewall.nix).
    ../patterns/imports.nix
    ./conduits.nix
    ./router.nix
    ./lan.nix
    ./dhcp.nix
    ./firewall.nix
    ./services.nix
    ./wifi.nix
    ./wan.nix
  ];
}
