# advisory-bot on forge.noosphere.uk opens auspex's nightly dependency security
# pull requests from its own fork (auspex ADR 0023, AUS-52), as its namesake on
# forge.ugalabugala.org does for rust-app-template (./forge-cerberus.nix): a
# generated password, and tofunix logs in as the bot to fork and to mint the
# token, which goes straight into auspex's ADVISORY_PR_TOKEN secret.
#
# Not hermes: that account's fork belongs to the Hermes agent, and this token sits
# in a CI secret.
#
# Read on auspex, never write: a fork pull request from an account that can write
# there runs CI without approval.
#
# First apply, in this order (docs/manual.md "Advisory bot for auspex"): the
# provider logs in when it is configured, so the account must exist before a full
# plan. Never regenerate the password var alone: the login would stop working.
{
  config,
  lib,
  noosphere,
  relic,
  vars,
  ...
}:
let
  inherit (config.scriptorium) owner;
  bot = "advisory-bot";
  repo = "auspex";
  credential = "tofunix-advisory-bot-noosphere-password";
in
lib.mkIf (builtins.pathExists (vars.shared credential credential)) {
  reliquary.advisory_bot_noosphere_password.generator = credential;

  resource.gitea_user.advisory_bot_noosphere = {
    provider = "gitea.noosphere";
    username = bot;
    login_name = bot;
    email = "advisory-bot@forge.${noosphere.domain}";
    password = relic "advisory_bot_noosphere_password" "password";
    # Unrestricted, like its namesake. auspex is public, and it writes only its fork.
    restricted = false;
    admin = false;
    active = true;
    # Its one fork. Caps forks only because the forge sets
    # ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT = false (nixidy apps/scriptorium/forgejo).
    max_repo_creation = 1;
    allow_create_organization = false;
    allow_git_hook = false;
    allow_import_local = false;
    send_notification = false;
    must_change_password = false;
    lifecycle.ignore_changes = [ "password" ];
  };

  resource.gitea_repository_collaborator."${repo}-advisory-bot-noosphere" = {
    provider = "gitea.noosphere";
    depends_on = [
      "gitea_user.advisory_bot_noosphere"
      "gitea_repository_branch_protection.${repo}"
    ];
    inherit owner repo;
    username = bot;
    permission = "read";
  };

  provider.gitea.advisory-noosphere = {
    inherit (config.provider.gitea.noosphere) base_url;
    username = bot;
    password = relic "advisory_bot_noosphere_password" "password";
  };

  # gitea_fork has no Actions setting. Forgejo's default leaves Actions off on a
  # new fork; the manual has the check.
  resource.gitea_fork."${repo}-advisory-bot-noosphere" = {
    provider = "gitea.advisory-noosphere";
    depends_on = [ "gitea_repository_collaborator.${repo}-advisory-bot-noosphere" ];
    inherit owner repo;
    lifecycle.prevent_destroy = true;
  };

  # No expiry: neither Forgejo's token API nor this resource has one. Rotate with
  # `-replace=gitea_token.advisory-bot-auspex`.
  resource.gitea_token."advisory-bot-${repo}" = {
    provider = "gitea.advisory-noosphere";
    depends_on = [ "gitea_user.advisory_bot_noosphere" ];
    name = "${repo}-advisories";
    scopes = [
      "write:repository"
      "read:user"
    ];
  };

  # The default forgejo provider is this forge.
  resource.forgejo_repository_actions_secret."${repo}-advisory-pr-token" = {
    inherit owner;
    repository = repo;
    name = "ADVISORY_PR_TOKEN";
    data = "\${gitea_token.advisory-bot-${repo}.token}";
  };
}
