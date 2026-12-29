# The repeater's uplink: its 5 GHz radio is a client of the router's Wi-Fi
# (../network/wifi.nix), staged OFF until the router's radios are on
# (docs/manual.md "Hallway repeater (HOM-95)").
#
# `station-bridge` passes the frames of everything behind the repeater with
# their own MAC addresses, which works between two MikroTik devices with
# wifi-qcom. defconf made wifi1 a port of `bridge`, so whatever is cabled to
# ether2 to ether5 is on the router's LAN.
#
# The name and the passphrase are the router's var, and end up in this state
# too (encrypted, like the router's).
{ lib, relic, ... }:
let
  # false until the cutover: until then the HT box may use the same network
  # name, and the repeater must not join that side. The plan must show exactly
  # one change: `disabled` on routeros_wifi.wifi1.
  uplinkActive = false;

  radios = {
    wifi1 = {
      name = "wifi1";
      disabled = !uplinkActive;
      configuration = {
        mode = "station-bridge";
        country = "Croatia";
        ssid = relic "wifi_secrets" "ssid";
      };
      channel = {
        band = "5ghz-ax";
        width = "20/40/80mhz";
        # The router picks the channel; look for it on all of them.
        skip_dfs_channels = "disabled";
      };
      security = {
        authentication_types = "wpa2-psk,wpa3-psk";
        passphrase = relic "wifi_secrets" "passphrase";
        # Access point features that defconf turns on or a client doesn't need.
        wps = "disable";
        ft = "false";
        ft_over_ds = "false";
      };
      lifecycle.prevent_destroy = true;
    };
    # Off: no Wi-Fi of its own yet. defconf would broadcast `MikroTik-…`.
    wifi2 = {
      name = "wifi2";
      disabled = true;
      lifecycle.prevent_destroy = true;
    };
  };
in
{
  reliquary.wifi_secrets = {
    generator = "tofunix-wifi-secret";
    sourceFile = "\${path.cwd}/vars/shared/tofunix-wifi-secret/tofunix-wifi-secret/value";
  };

  importBlocks = lib.mapAttrsToList (name: _: {
    to = "routeros_wifi.${name}";
    id = "name=${name}";
  }) radios;

  resource.routeros_wifi = radios;
}
