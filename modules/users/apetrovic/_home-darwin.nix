{
  self,
  pkgs,
  ...
}:
{
  imports = [
    self.inputs.home-manager.darwinModules.home-manager
  ];

  home-manager.backupFileExtension = "bak";
  home-manager.useGlobalPkgs = true;
  home-manager.useUserPackages = true;
  home-manager.extraSpecialArgs = { inherit self; };

  home-manager.users.apetrovic = {
    imports = [
      self.homeModules.apetrovic-darwin
    ];
  };
}
