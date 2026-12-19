# The `laptop` role (./_laptop.nix), on every machine tagged `laptop` in
# inventory/machines.nix.
{
  clan.modules."@imperium/laptop" = import ./_laptop.nix;

  clan.inventory.instances.laptop = {
    module.input = "self";
    module.name = "@imperium/laptop";

    roles.default.tags.laptop = { };
  };
}
