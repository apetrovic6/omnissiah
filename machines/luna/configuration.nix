{ self, ... }: {
  imports = [ self.nixosModules.taghmata-node ];

  services.imperium.forgejoEphemeral.nodeMemory = 3;
}
