# Root's password on every NixOS machine, from clan-core's users service: the
# hash is deployed, the plaintext stays encrypted in vars/ for console logins
# (`clan vars get <machine> user-password-root/user-password`). It replaces the
# deprecated admin service's root-password generator (HOM-217); the existing
# passwords were copied into user-password-root, so none changed. A new machine
# gets a random xkcdpass one.
# Docs: https://docs.clan.lol/services/official/users
{
  clan.inventory.instances.root-user = {
    module = {
      name = "users";
      input = "clan-core";
    };
    roles.default.tags.nixos = { };
    roles.default.settings = {
      user = "root";
      prompt = false;
    };
  };
}
