{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      forgejo-admin-secret = {
        namespace = "forgejo";
        prompts.username = {
          description = "Enter Forgejo Admin Username: ";
          type = "line";
        };
        prompts.password.description = "Enter Forgejo Admin Password: ";
        data = {
          username = "$username";
          password = "$password";
        };
      };
    };
  };
}
