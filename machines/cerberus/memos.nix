# Memos runs on taghmata. Keep the old LAN/VPN URL without running a second
# writer; the operator migrates and verifies state before deploying this host.
{ self, config, ... }:
{
  services.caddy.virtualHosts."${self.lib.mkDomain "memos"}".extraConfig =
    self.lib.mkRedirectVHost "https://memos.${config.noosphere.domain}";
}
