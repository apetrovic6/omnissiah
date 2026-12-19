# Journal shipping to VictoriaLogs on every NixOS machine; the NixOS side is
# nixosModules.log-shipping (modules/rites/log-shipping.nix).
{
  clan.modules."@imperium/log-shipping" = {
    _class = "clan.service";
    manifest.name = "log-shipping";
    manifest.readme = "Ship the local system journal to VictoriaLogs.";
    roles.client = {
      description = "Upload the system journal using this host's credentials.";
      perInstance.nixosModule =
        { self, ... }:
        {
          imports = [ self.nixosModules.log-shipping ];
          services.imperium.logShipping.enable = true;
        };
    };
  };

  clan.inventory.instances.log-shipping = {
    module.input = "self";
    module.name = "@imperium/log-shipping";
    roles.client.tags.nixos = { };
  };
}
