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
  # Made in the UI before tofu managed groups, and imported (docs/manual.md
  # "Pocket ID users"). No app in this repository matches on them yet.
  owner = {
    name = "Owner";
    friendly_name = "Owner";
  };
  noosphere = {
    name = "noosphere";
    friendly_name = "Noosphere";
  };
  # cluster-admin on taghmata through kubectl's OIDC login (HOM-177): the
  # apiserver prefixes the claim, so RBAC binds the Group `oidc:k8s-admins`
  # (nixidy app kube-access). Only the owner belongs to it; a separate group,
  # so being in Admin does not by itself grant the cluster.
  k8s_admins = {
    name = "k8s-admins";
    friendly_name = "Kubernetes Admins";
  };
}
