# The `dev` role (./_dev.nix), on every machine tagged `dev` in
# inventory/machines.nix.
{
  clan.modules."@imperium/dev" = import ./_dev.nix;

  clan.inventory.instances.dev = {
    module.input = "self";
    module.name = "@imperium/dev";

    roles.default.tags.dev = { };
  };
}
