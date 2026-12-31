{ self, config, ... }:
{
  services.imperium.vaultwarden = {
    enable = true;
    port = 8222;
    config = {
      # No self-registration: anyone who reaches the vhost could create an
      # account. Invitations (admin page) still work.
      SIGNUPS_ALLOWED = false;
      WEBSOCKET_ENABLED = true;
      WEBSOCKET_ADDRESS = "127.0.0.1";
      WEBSOCKET_PORT = 3012;

      PUSH_ENABLED = false;

      INCOMPLETE_2FA_TIME_LIMIT = 5;

      ROCKET_ADDRESS = "127.0.0.1";
      ROCKET_LOG = "critical";
    };
  };

  # A tile on the Glance Services page (modules/rites/dashboard.nix).
  imperium.dashboard.vaultwarden = {
    category = "productivity";
    description = "Password manager";
    family = "Passwords";
    url = "https://${config.services.imperium.vaultwarden.subdomain}.${self.lib.lab.domain}";
    checkUrl = "https://${config.services.imperium.vaultwarden.subdomain}.${self.lib.lab.domain}/alive";
    icon = "di:vaultwarden-light";
  };
}
