# PostgreSQL for the services on this machine, backed up to the NAS nightly.
{
  self,
  pkgs,
  ...
}:
{
  imports = [ self.nixosModules.postgresql ];

  services.imperium.postgresql = {
    enable = true;
    listenAddresses = "*";
    openFirewall = true;
    # The major version the data directory runs. Moving to 18 needs a planned
    # pg_upgrade with a fresh backup first (HOM-13), never a routine deploy.
    package = pkgs.postgresql_17;

    extensions = {
      vector = ps: ps.pgvector;
      vchord = ps: ps.vectorchord;
    };

    authentication = ''
      # TYPE  DATABASE  USER      ADDRESS         METHOD
      local   all       all                       peer
      host    all       all       127.0.0.1/32    scram-sha-256
      host    all       all       ::1/128         scram-sha-256
      host    all       all       ${self.lib.lan.cidr}  scram-sha-256
    '';

    backup = {
      enable = true;
      location = "/mnt/nas/postgres_backup/manjo";
      startAt = "*-*-* 01:15:00";
    };

    users.vaultwarden = {
      databases = [ "vaultwarden" ];
      ensureDBOwnership = true;
      # rotate: clan vars generate --regenerate --generator postgresql-vaultwarden cerberus + deploy (postgresql-password-init re-ALTERs the role; vaultwarden.service restarts)
      generatePassword = true;
    };

    users.forgejo = {
      databases = [ "forgejo" ];
      ensureDBOwnership = true;
      # rotate: clan vars generate --regenerate --generator postgresql-forgejo cerberus + deploy (postgresql-password-init re-ALTERs the role; forgejo.service restarts)
      generatePassword = true;
    };

    users.hass = {
      databases = [ "hass" ];
      ensureDBOwnership = true;
      # rotate: clan vars generate --regenerate --generator postgresql-hass cerberus + deploy (postgresql-password-init re-ALTERs the role; home-assistant.service restarts)
      generatePassword = true;
    };

    users.immich = {
      databases = [ "immich" ];
      ensureDBOwnership = true;
      # rotate: clan vars generate --regenerate --generator postgresql-immich cerberus + deploy (postgresql-password-init re-ALTERs the role; immich restarts)
      generatePassword = true;
      extensions = [
        "unaccent"
        "uuid-ossp"
        "cube"
        "earthdistance"
        "pg_trgm"
        "vector"
        "vchord"
      ];
    };
  };
}
