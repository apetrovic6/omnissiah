{
  self,
  pkgs,
  ...
}:
let
  llm = self.inputs.magos.inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system};
in
{
  imports = [ self.inputs.home-manager.nixosModules.default ];

  nixpkgs.overlays = [
    self.overlays.helix
    self.overlays.herdr
  ];
  home-manager = {
    extraSpecialArgs = { inherit self; };
    useGlobalPkgs = true;
    useUserPackages = true;
    backupFileExtension = "bak";

    users.apetrovic = {
      imports = [
        self.homeModules.apetrovic-git
        self.inputs.magos.homeModules.herdr
      ];

      home.stateVersion = "26.05";
      home.packages = [
        pkgs.helix
        pkgs.herdr
      ];
      # From llm-agents.nix, like the workstations (modules/stc/_workstation.nix).
      programs.claude-code = {
        enable = true;
        package = llm.claude-code;
      };
      programs.codex = {
        enable = true;
        package = llm.codex;
      };
      magos.herdr.claude.enable = true;
    };
  };
}
