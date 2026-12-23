# Keep the legacy DAV URL on Cerberus without running a second writer.
{
  self,
  config,
  pkgs,
  ...
}:
let
  upstream = "dav.${config.noosphere.domain}";
in
{
  # Database — merges into services.imperium.postgresql from database.nix.
  # DAViCal moved to taghmata (dav.noosphere.uk); keep the local database and
  # role intact until explicit retirement, without taking stale nightly dumps.
  services.imperium.postgresql.users.davical = {
    databases = [ "davical" ];
    ensureDBOwnership = true;
    passwordDependency = "davical-secrets";
  };
  services.imperium.postgresql.backup.excludeDatabases = [ "davical" ];

  # Auto-generated, no prompts: the DB password (also consumed by Postgres via
  # the `password` file) and SECRET_KEY (set-/forgot-password tokens; rotating
  # it invalidates outstanding tokens). Hex only — a password containing
  # @ / % breaks the DATABASE URL parsing (as everywhere else on this host).
  clan.core.vars.generators.davical-secrets = {
    files."password" = {
      secret = true;
    };
    files."davical.env" = {
      secret = true;
      mode = "0400";
    };
    runtimeInputs = with pkgs; [
      coreutils
      openssl
    ];
    # OWNER_DSN intentionally unset: davical owns the database
    # (ensureDBOwnership), so `db init` runs in single-role mode.
    script = ''
      DB_PASSWORD="$(openssl rand -hex 24)"
      SECRET_KEY="$(openssl rand -hex 32)"
      printf '%s' "$DB_PASSWORD" > "$out/password"
      cat > "$out/davical.env" <<EOF
      DATABASE=postgres://davical:$DB_PASSWORD@127.0.0.1:5432/davical?sslmode=disable
      SECRET_KEY=$SECRET_KEY
      EOF
    '';
  };

  services.caddy.virtualHosts."${self.lib.mkDomain "dav"}".extraConfig = ''
    # The canonical name resolves back to Cerberus on some networks.
    # Connect to the Traefik VIP but use the ingress name for routing and TLS.
    reverse_proxy https://${self.lib.vips.traefik} {
      header_up Host ${upstream}
      transport http {
        tls_server_name ${upstream}
      }
    }
    tls {
      dns cloudflare {$CLOUDFLARE_API_TOKEN}
      resolvers 1.1.1.1 1.0.0.1
    }
  '';
}
