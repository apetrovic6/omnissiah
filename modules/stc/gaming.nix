# The `gaming` role (./_gaming.nix), on every machine tagged `gaming` in
# inventory/machines.nix.
{
  clan.modules."@imperium/gaming" = import ./_gaming.nix;

  clan.inventory.instances.gaming = {
    module.input = "self";
    module.name = "@imperium/gaming";

    roles.default.tags.gaming = { };
  };
}
