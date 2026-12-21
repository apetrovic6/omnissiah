{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      tofunix-pocketid-secret = {
        prompts.api-key.description = "PocketId API token (Settings -> Administration -> API Keys)";
        data.api_key = "$api_key";
      };

      # The owner's own account (pharos/default.nix, `pocketid_user.manjo`),
      # imported rather than created: the same four fields as lu's.
      tofunix-pocketid-owner = {
        file = "tofunix-pocketid-secret";
        prompts = {
          username = {
            description = "Your Pocket ID username, exactly as it is now";
            type = "line";
          };
          email = {
            description = "Your Pocket ID email, exactly as it is now";
            type = "line";
          };
          first-name = {
            description = "Your first name, exactly as it is now";
            type = "line";
          };
          last-name = {
            description = "Your last name, exactly as it is now";
            type = "line";
          };
        };
        data = {
          username = "$username";
          email = "$email";
          first_name = "$first_name";
          last_name = "$last_name";
        };
      };

      tofunix-pocketid-lu = {
        file = "tofunix-pocketid-secret";
        prompts = {
          username = {
            description = "Username";
            type = "line";
          };
          email = {
            description = "Email";
            type = "line";
          };
          first-name = {
            description = "First Name:";
            type = "line";
          };
          last-name = {
            description = "Last Name:";
            type = "line";
          };
        };
        data = {
          username = "$username";
          email = "$email";
          first_name = "$first_name";
          last_name = "$last_name";
        };
      };
    };
  };
}
