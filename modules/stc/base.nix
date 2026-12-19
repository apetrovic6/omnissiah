# The `base` role (./_base.nix), on every machine tagged `base` in
# inventory/machines.nix.
{
  clan.modules."@imperium/base" = import ./_base.nix;

  clan.inventory.instances.base = {
    module.input = "self";
    module.name = "@imperium/base";

    roles.default.tags.base = { };
  };
}
