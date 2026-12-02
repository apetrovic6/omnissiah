# Forgejo, with its repositories on the NAS.
{
  self,
  config,
  pkgs,
  ...
}:
let
  baseDomain = config.clan.core.vars.generators."caddy-env".files."domain".value;
in
{
  users.users.forgejo.extraGroups = [ "git" ];

  users.groups.git = {
    gid = 65540;
  };

  # Keep external targets and allow delivery to the Hermes webhook on ryza:8644.
  services.forgejo.settings.webhook.ALLOWED_HOST_LIST = "external,${self.lib.hosts.ryza}";

  # Keep the Forgejo ceiling above the Machines workflow's five-hour build timeout.
  services.forgejo.settings.actions.ENDLESS_TASK_TIMEOUT = "6h";

  # Count forks against a user's max_repo_creation. Forgejo's default (true)
  # lets anyone fork without limit; Hermes is unrestricted and can see every
  # public repo, so its tofunix cap is the bound (HOM-32 step 17).
  services.forgejo.settings.repository.ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT = false;

  services.imperium.forgejo = {
    enable = true;
    package = pkgs.forgejo;

    user = "forgejo";
    group = "git";

    stateDir = "/mnt/nas/git";

    port = 9000;
    host = "127.0.0.1";
    subdomain = "forge";
    domain = baseDomain;

    sshPort = 2222;
    startSshServer = true;

    database = {
      host = "127.0.0.1";
      name = "forgejo";
      user = "forgejo";
    };

    sso = {
      enable = false;
      providerName = "Pocket ID";
      autoDiscoverUrl = "https://id.noosphere.uk/.well-known/openid-configuration";
    };
  };

  # A tile on the Glance Services page (modules/rites/dashboard.nix), titled
  # "(Cerberus)" because the cluster's forge.noosphere.uk is a different
  # Forgejo, with its own tile "Forgejo (Noosphere)" in the same section.
  imperium.dashboard.forgejo = {
    category = "platform";
    description = "Main forge and Actions runners";
    title = "Forgejo (Cerberus)";
    url = "https://${config.services.imperium.forgejo.subdomain}.${self.lib.lab.domain}";
    checkUrl = "https://${config.services.imperium.forgejo.subdomain}.${self.lib.lab.domain}/api/healthz";
  };
}
