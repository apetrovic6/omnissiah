{ self, ... }:
{
  flake.nixosModules.reliquary =
    { pkgs, ... }:
    {
      clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
        davical-k8s-secret-key = {
          namespace = "davical";
          secretName = "davical-secret-key";
          random.key = "-hex 32";
          data.secret-key = "$key";
        };
      };
    };
}
