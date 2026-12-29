# The repeater's management services: the same choice as the router's
# (../network/services.nix, which has the reasons). defconf's firewall and its
# LAN list, which holds the bridge, stay as they are and are not adopted.
let
  service = numbers: port: disabled: { inherit numbers port disabled; };
in
{
  resource = {
    routeros_ip_service = {
      # tofu's REST API and WebFig. Signed by hand with the router's CA.
      www_ssl = service "www-ssl" 443 false // {
        certificate = "hallway-www";
      };
      ssh = service "ssh" 22 false;
      winbox = service "winbox" 8291 false;

      www = service "www" 80 true;
      telnet = service "telnet" 23 true;
      ftp = service "ftp" 21 true;
      api = service "api" 8728 true;
      api_ssl = service "api-ssl" 8729 true;
    };

    # MAC WinBox stays on defconf's LAN list, the fallback without an address.
    routeros_tool_mac_server.hallway.allowed_interface_list = "none";
    routeros_tool_bandwidth_server.hallway.enabled = false;
  };
}
