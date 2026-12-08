{ self, ... }: {
  imports = [ self.nixosModules.taghmata-node ];

  services.imperium.taghmata.rke2.server.nodeLabels = [ "node.longhorn.io/create-default-disk=true" ];

  services.openssh = {
    enable = true;
    ports = [ 22 ];
    settings = {
      PasswordAuthentication = false;
    };
  };
}
