# The RKE2 cluster, see ./_taghmata.nix. Roles follow the machine tags in
# inventory/machines.nix: a machine tagged both is a control-plane node that
# also takes workloads, `fabricator` alone is control plane only.
{
  clan.modules."@imperium/taghmata" = import ./_taghmata.nix;

  clan.inventory.instances.taghmata = {
    module.input = "self";
    module.name = "@imperium/taghmata";

    roles.fabricator.tags.fabricator = { };
    roles.skitarii.tags.skitarii = { };

    # The node that initialised the cluster; the others register with it.
    roles.fabricator.machines.terra.settings.founder = true;
  };
}
