# clan-core's admin service on every machine: a root password and SSH access
# for the key below. Docs: https://docs.clan.lol/reference/clanServices/admin/
{
  clan.inventory.instances.admin = {
    roles.default.tags.all = { };
    roles.default.settings.allowedKeys = {
      # SSH access to every machine ("tags.all"). Per machine, use
      # users.users.root.openssh.authorizedKeys.keys instead.
      "admin" = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOuTvHKw/dHSm0NLjCQsk/9sPyNRerLB/wWuwitVpvdg";
    };
  };
}
