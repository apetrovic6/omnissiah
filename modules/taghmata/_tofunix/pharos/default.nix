# Pocket ID (id.noosphere.uk): groups and users. The OIDC clients are in
# ./clients.nix.
{
  ref,
  relic,
  ...
}:
{
  imports = [ ./clients.nix ];

  # Pocket ID's own settings. Only what is set here is managed; the provider
  # leaves every other setting as it is in the UI.
  resource.pocketid_application_config.this = {
    # Minutes a sign-in lasts after "Stay signed in": 7 days (the default is
    # one). Without that choice it ends after 20 idle minutes. It also limits
    # the single sign-on session of every app (nixidy app sso, README.md).
    session_duration = toString (7 * 24 * 60);
  };
  # Imported, so that the plan shows the value it replaces.
  importBlocks = [
    {
      to = "pocketid_application_config.this";
      id = "application-configuration";
    }
  ];

  # A second file of the same generator: one person's details.
  reliquary.pocket_lu_user = {
    generator = "tofunix-pocketid-lu";
    file = "tofunix-pocketid-secret";
  };

  reliquary.pocket_owner_user = {
    generator = "tofunix-pocketid-owner";
    file = "tofunix-pocketid-secret";
  };

  # The table is shared with the ingress helper's `sso.groups`.
  resource.pocketid_group = import ../../_pocketid-groups.nix;

  resource.pocketid_user.lu = {
    username = relic "pocket_lu_user" "username";
    email = relic "pocket_lu_user" "email";
    first_name = relic "pocket_lu_user" "first_name";
    last_name = relic "pocket_lu_user" "last_name";
    # Left unset, the provider sends false, and oauth2-proxy (nixidy app sso)
    # refuses unverified addresses with 403 "email not verified".
    email_verified = true;
    groups = [
      ref.pocketid_group.users.id
      ref.pocketid_group.developers.id
    ];
  };

  # The owner's account. It was made by hand at Pocket ID's first start and
  # is imported, not created; docs/manual.md "Pocket ID users". `groups` and
  # the unset optional fields (locale, custom_claims) are authoritative: a
  # group missing here is a group an apply leaves. Losing `admin` or
  # `is_admin` locks you out of the UI that would fix it, so read every plan
  # that touches this resource.
  resource.pocketid_user.manjo = {
    username = relic "pocket_owner_user" "username";
    email = relic "pocket_owner_user" "email";
    first_name = relic "pocket_owner_user" "first_name";
    last_name = relic "pocket_owner_user" "last_name";
    # What Pocket ID shows now. Left unset, the provider recomputes it, and
    # email_verified defaults to false: apps that trust only verified email
    # would stop matching the account.
    display_name = "${relic "pocket_owner_user" "first_name"} ${relic "pocket_owner_user" "last_name"}";
    email_verified = true;
    # The UI language. Left unset, the provider clears it (v3 plan, 2026-12-25)
    # and the UI follows the browser instead.
    locale = "en";
    is_admin = true;
    disabled = false;
    groups = [
      ref.pocketid_group.admin.id
      ref.pocketid_group.argocd_admins.id
      ref.pocketid_group.users.id
      ref.pocketid_group.owner.id
      ref.pocketid_group.noosphere.id
      ref.pocketid_group.k8s_admins.id
    ];
    lifecycle.prevent_destroy = true;
  };
}
