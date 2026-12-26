# The hAP ax3's Wi-Fi: one network on both radios, staged OFF until the cutover
# (docs/manual.md "Wi-Fi (HOM-95)").
#
# The network name and the passphrase both come from the
# `tofunix-wifi-secret` var: this repository is public, and a home SSID can be
# looked up to a street address.
#
# Every setting is inline on the radio, not in a /interface/wifi profile.
# defconf sets its SSID and passphrase inline, and inline wins over a profile,
# so a profile would be silently ignored. The provider writes inline settings
# key by key: a defconf key that is not listed here keeps its value.
#
# Defconf made wifi1 and wifi2 ports of `bridge`, so clients are on the LAN
# list and the firewall needs nothing.
{ lib, relic, ... }:
let
  # false until the cutover: until then the hAP's DHCP server is off
  # (./dhcp.nix) and a client that joined would get no address. Off, the radios
  # also stop broadcasting defconf's network.
  wifiActive = false;

  radio = name: channel: {
    inherit name channel;
    disabled = !wifiActive;
    configuration = {
      mode = "ap";
      # Which channels and transmit powers are legal.
      country = "Croatia";
      ssid = relic "wifi_secrets" "ssid";
    };
    security = {
      # WPA3 where the client can, WPA2 for the rest.
      authentication_types = "wpa2-psk,wpa3-psk";
      passphrase = relic "wifi_secrets" "passphrase";
      # For the HT extenders. The radio accepts WPS only for the two minutes
      # after `/interface/wifi/wps-push-button <radio>`; never by PIN. Back to
      # "disable" once MikroTik access points replace them.
      wps = "push-button";
      # 802.11r: clients move between the two radios without a full login.
      ft = "true";
      ft_over_ds = "true";
    };
    # Hardware: it can't be deleted, only reconfigured.
    lifecycle.prevent_destroy = true;
  };
  radios = {
    wifi1 = radio "wifi1" {
      band = "5ghz-ax";
      width = "20/40/80mhz";
      # Skip only the channels that need a 10-minute radar check.
      skip_dfs_channels = "10min-cac";
    };
    wifi2 = radio "wifi2" {
      band = "2ghz-ax";
      # 40 MHz on 2.4 GHz mostly overlaps the neighbours.
      width = "20mhz";
      # Defconf's value, no effect on 2.4 GHz: set so the plan shows no diff.
      skip_dfs_channels = "10min-cac";
    };
  };
in
{
  reliquary.wifi_secrets = {
    generator = "tofunix-wifi-secret";
    # As for routeros_secrets (./conduits.nix): the flake builds before the
    # owner has generated the var. A plan needs it.
    sourceFile = "\${path.cwd}/vars/shared/tofunix-wifi-secret/tofunix-wifi-secret/value";
  };

  # The radios exist already. Should `name=` fail at plan time, use the `*N` ids
  # from `:put [/interface/wifi get [print show-ids]]`.
  importBlocks = lib.mapAttrsToList (name: _: {
    to = "routeros_wifi.${name}";
    id = "name=${name}";
  }) radios;

  resource.routeros_wifi = radios;
}
