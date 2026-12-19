# The `workstation` role (./_workstation.nix), on every machine tagged `workstation` in
# inventory/machines.nix.
{
  clan.modules."@imperium/workstation" = import ./_workstation.nix;

  clan.inventory.instances.workstation = {
    module.input = "self";
    module.name = "@imperium/workstation";

    roles.default.tags.workstation = { };
  };
}
