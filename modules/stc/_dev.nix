#
# {self, ...}: {
#   flake.nixosModules.service-dev = {
#     config,
#     lib,
#     pkgs,
#     ...
#   }:
{
  _class = "clan.service";
  manifest.name = "dev";
  manifest.readme = "Development tools (tag `dev`).";

  roles.default.description = "Dev related tools";

  roles.default.perInstance.nixosModule =
    {
      lib,
      pkgs,
      ...
    }:
    {
      environment.systemPackages = with pkgs; [
        insomnia
        postman
        devenv
        lazydocker
        lazygit
        steam-run
        android-tools
      ];

      programs.direnv = {
        enable = true;
        enableZshIntegration = true;
        enableBashIntegration = true;
        # direnvrcExtra = ''
        #   source <(${pkgs.devenv}/bin/devenv direnvrc)
        # '';
      };
    };
  #};
}
