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

    # Where keepalived announces the Kubernetes API VIP (HOM-232).
    roles.fabricator.machines.terra.settings.apiVipInterface = "enp1s0";
    roles.fabricator.machines.mars.settings.apiVipInterface = "enp5s0";
    roles.fabricator.machines.phobos.settings.apiVipInterface = "ens18";
  };
}
