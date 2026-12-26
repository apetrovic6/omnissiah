# The hAP's management plane and the services it runs, beside its firewall
# (./firewall.nix; docs/manual.md "Firewall and NAT (HOM-95)").
#
# Every resource here is a RouterOS setting, not an object: creating it sets
# the existing service or menu, and destroying it only drops it from the
# state, leaving the router as it is. The exception is routeros_ip_dns, whose
# destroy resets DNS, its `servers` included.
let
  lanList = "\${routeros_interface_list.lan.name}";

  # Who may reach a service is the firewall's job (input_management: the LAN
  # interface list), so no service has an address restriction of its own: an
  # address prefix would have to change at the cutover. Ports stay the
  # defaults.
  #
  # The hand-set `<workstation-ip>/32` on www-ssl survives the first apply:
  # on a create, provider 1.99.1 skips an optional string equal to its ""
  # default, so `address = ""` is not sent. The second plan shows the diff and
  # its apply, an update, clears it. An import block can't help: the
  # service's importer stores the router's `.id` (`*6`), and its Read then
  # looks that up as a name and drops the resource ("non-existent object").
  # Every other field here is sent on create: `disabled` is set explicitly
  # and `port` is required.
  enabled = {
    # tofu's REST API (hosturl https://…) and WebFig.
    www_ssl = {
      numbers = "www-ssl";
      port = 443;
      # Made by hand on the router; valid for 192.168.88.1 and 192.168.1.1.
      certificate = "hap-www-lan";
    };
    ssh = {
      numbers = "ssh";
      port = 22;
    };
    winbox = {
      numbers = "winbox";
      port = 8291;
    };
  };
  # Plain-text or unused. `www` is plain-HTTP WebFig and REST, which sends the
  # password in clear; tofu uses www-ssl. tofu uses REST, not the API.
  disabled = {
    www = {
      numbers = "www";
      port = 80;
    };
    telnet = {
      numbers = "telnet";
      port = 23;
    };
    ftp = {
      numbers = "ftp";
      port = 21;
    };
    api = {
      numbers = "api";
      port = 8728;
    };
    api_ssl = {
      numbers = "api-ssl";
      port = 8729;
    };
  };
in
{
  resource = {
    routeros_ip_service =
      builtins.mapAttrs (
        _: s:
        s
        // {
          address = "";
          disabled = false;
        }
      ) enabled
      // builtins.mapAttrs (_: s: s // { disabled = true; }) disabled;

    # The DHCP network hands out the Blocky resolvers, and nothing on the
    # router needs it to answer queries. `servers` stays unset: the router
    # resolves for itself through the uplink's peer DNS.
    routeros_ip_dns.hap.allow_remote_requests = false;

    # HT gives no IPv6, and nothing here needs it; off, there is no IPv6
    # ruleset to keep. Turning it back on needs an IPv6 firewall first.
    routeros_ipv6_settings.hap.disable_ipv6 = true;

    # MAC WinBox on LAN is the fallback when IP access is lost
    # (docs/manual.md "Firewall and NAT (HOM-95)"). MAC-Telnet is plain text:
    # off.
    routeros_tool_mac_server_winbox.hap.allowed_interface_list = lanList;
    routeros_tool_mac_server.hap.allowed_interface_list = "none";

    # Never advertise the router on WAN.
    routeros_ip_neighbor_discovery_settings.hap.discover_interface_list = lanList;

    # No UPnP (RouterOS's default, pinned) and no bandwidth-test server (on by
    # default in RouterOS 7).
    routeros_ip_upnp.hap.enabled = false;
    routeros_tool_bandwidth_server.hap.enabled = false;
  };
}
