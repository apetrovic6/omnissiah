# Forgejo, with its repositories on the NAS.
{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  baseDomain = config.clan.core.vars.generators."caddy-env".files."domain".value;
  fcfg = config.services.forgejo;
in
{
  users.users.forgejo.extraGroups = [ "git" ];

  # `forgejo` as an admin, with the service's own environment, for the admin
  # CLI by hand (`ssh root@cerberus forgejo-admin forgejo-cli actions ...`).
  # Running the binary bare fails: it needs the work dir, the custom dir and
  # the DB password, which the unit only hands the web process.
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "forgejo-admin" ''
      cd ${fcfg.stateDir}
      exec ${pkgs.util-linux}/bin/runuser -u ${fcfg.user} -- env \
        FORGEJO_WORK_DIR=${fcfg.stateDir} \
        FORGEJO_CUSTOM=${fcfg.customDir} \
        ${
          lib.optionalString (
            fcfg.database.passwordFile != null
          ) "FORGEJO__DATABASE__PASSWD__FILE=${fcfg.database.passwordFile}"
        } \
        ${fcfg.package}/bin/forgejo "$@"
    '')
  ];

  users.groups.git = {
    gid = 65540;
  };

  services.forgejo.package = pkgs.forgejo;

  # Keep external targets and allow delivery to the Hermes webhook on ryza:8644.
  services.forgejo.settings.webhook.ALLOWED_HOST_LIST = "external,${self.lib.hosts.ryza.ip}";

  # Keep the Forgejo ceiling above the Machines workflow's five-hour build timeout.
  services.forgejo.settings.actions.ENDLESS_TASK_TIMEOUT = "6h";

  # Count forks against a user's max_repo_creation. Forgejo's default (true)
  # lets anyone fork without limit; Hermes is unrestricted and can see every
  # public repo, so its tofunix cap is the bound (HOM-32 step 17).
  services.forgejo.settings.repository.ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT = false;

  # No open sign-up form (HOM-54): accounts come only from Pocket ID's first sign-in
  # (external registration), never from /user/sign_up.
  services.forgejo.settings.service = {
    ALLOW_ONLY_EXTERNAL_REGISTRATION = true;
    SHOW_REGISTRATION_BUTTON = false;
  };

  services.imperium.forgejo = {
    enable = true;

    user = "forgejo";
    group = "git";

    stateDir = "/mnt/nas/git";

    port = 9000;
    host = "127.0.0.1";
    subdomain = "forge";
    domain = baseDomain;

    sshPort = 2222;
    startSshServer = true;

    # Git LFS, stored next to the repositories in the NAS-backed state dir
    # (${stateDir}/data/lfs), so the same NAS snapshots cover it.
    lfs.enable = true;

    database = {
      host = "127.0.0.1";
      name = "forgejo";
      user = "forgejo";
    };

    sso = {
      enable = true;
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
