# The Pocket ID groups, by resource key: one table for both sides.
#
#  - tofunix creates them (_tofunix/pharos/default.nix, `pocketid_group`).
#  - The ingress helper's `sso.groups` (nixidy/_modules/ingress.nix) takes the
#    keys, so a typo fails evaluation, and writes the `name` into the SSO
#    Middleware's allowed_groups: Pocket ID puts the group's name, not its key
#    or id, in the `groups` claim.
#
# Renaming a key makes tofunix destroy and recreate the group (a new id, so
# memberships and client restrictions reset). Rename `name` only together
# with every app that matches on it.
{
  admin = {
    name = "Admin";
    friendly_name = "Administrators";
  };
  argocd_admins = {
    name = "ArgoCDAdmins";
    friendly_name = "ArgoCD Admins";
  };
  users = {
    name = "User";
    friendly_name = "Users";
  };
  developers = {
    name = "developers";
    friendly_name = "Developers";
  };
  # Deliberately empty: the SSO trial restricts its "denied" hosts to it, to
  # see what a forward-auth service does with a logged-in user who is not
  # allowed. Goes with the trial.
  sso_trial_nobody = {
    name = "SsoTrialNobody";
    friendly_name = "SSO trial: nobody";
  };
}
