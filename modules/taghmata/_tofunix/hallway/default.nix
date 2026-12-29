# The OpenTofu configuration of the upstairs hallway's access point, a MikroTik
# hAP ax2 that repeats the router's Wi-Fi (docs/manual.md "Hallway repeater
# (HOM-95)"). Built into `nix run .#tofunix.hallway` by ../../tofunix.nix.
#
#   device.nix    the RouterOS provider, its login, identity, address and DNS
#   services.nix  its management services
#   wifi.nix      its uplink over 5 GHz, staged off
#
# Its own state, so that a plan of the router (../network) works while this
# device is off, and the other way round.
{
  imports = [
    (import ../patterns/encrypted-state.nix "hallway")
    ../patterns/reliquary.nix
    ../patterns/imports.nix
    ./device.nix
    ./services.nix
    ./wifi.nix
  ];
}
