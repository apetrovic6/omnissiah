{ self, ... }:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs (
      {
        tofunix-forgejo-nix-secret = {
          recipient = ownerAgePq;
          prompts.forgejo-token.description = "API token for cerberus Forgejo (forge.${self.lib.lab.domain}) — Settings → Applications → Generate Token";
          data.forgejo_token = "$forgejo_token";
        };
        tofunix-hermes-forgejo-password = {
          recipient = ownerAgePq;
          random.password = "-hex 16";
          data.password = "$password";
        };
        tofunix-hermes-forgejo-forks = {
          recipient = ownerAgePq;
          prompts.forgejo-token.description = "Operator-only Cerberus PAT belonging to hermes (all repositories, write:repository, read:organization, read:user)";
          data.forgejo_token = "$forgejo_token";
        };
        # advisory-bot's password, as for ci-bot below. tofunix manages the account
        # with it, logs in as advisory-bot to fork the template and to mint the
        # PAT it writes to the template's ADVISORY_PR_TOKEN secret (the nightly
        # advisory job, rust-app-template RT-122), so no PAT is made by hand.
        tofunix-advisory-bot-forgejo-password = {
          recipient = ownerAgePq;
          random.password = "-hex 16";
          data.password = "$password";
        };
        # manjo's registry PAT, written by tofunix to the REGISTRY_TOKEN secret of
        # every repo that pushes images to forge.<domain>/manjo/. Made by hand:
        # packages under a user can be pushed only by that user (Forgejo 15
        # services/packages/perm.go; the Actions token gets read), and tofunix
        # would need manjo's password to mint a token for it.
        tofunix-forgejo-registry-token = {
          recipient = ownerAgePq;
          prompts.forgejo-token.description = "Cerberus PAT belonging to manjo, write:package only (REGISTRY_TOKEN for fishing and nopresh)";
          data.forgejo_token = "$forgejo_token";
        };
        # ci-bot's password. tofunix creates the account with it and logs in as
        # ci-bot to mint the PAT that omnissiah's Machines workflow opens its
        # pull requests with (CI_PUSH_TOKEN), so no PAT is made by hand.
        tofunix-ci-bot-forgejo-password = {
          recipient = ownerAgePq;
          random.password = "-hex 16";
          data.password = "$password";
        };
        tofunix-hermes-noosphere-password = {
          recipient = ownerAgePq;
          random.password = "-hex 16";
          data.password = "$password";
        };
        # glance-reader's password on forge.noosphere.uk. tofunix creates the
        # restricted read-only account with it and logs in as glance-reader to
        # mint the read:repository token the Glance Hermes card uses, written
        # straight into the glance namespace; no token is made by hand.
        tofunix-glance-reader-noosphere-password = {
          recipient = ownerAgePq;
          random.password = "-hex 16";
          data.password = "$password";
        };
        # advisory-bot's password on forge.noosphere.uk, as for its namesake above,
        # for auspex (_tofunix/scriptorium/auspex-advisory-bot.nix).
        tofunix-advisory-bot-noosphere-password = {
          recipient = ownerAgePq;
          random.password = "-hex 16";
          data.password = "$password";
        };
        tofunix-hermes-noosphere-forks = {
          recipient = ownerAgePq;
          prompts.forgejo-token.description = "Operator-only noosphere PAT belonging to hermes (all repositories, write:repository, read:organization, read:user)";
          data.forgejo_token = "$forgejo_token";
        };
      }
      # Each OpenRig instance's forge account password (rites/_openrig-instances.nix):
      # tofunix creates `rig-<name>` with it; nothing logs in with it.
      // pkgs.lib.mapAttrs' (
        name: _:
        pkgs.lib.nameValuePair "tofunix-rig-${name}-forgejo-password" {
          recipient = ownerAgePq;
          random.password = "-hex 16";
          data.password = "$password";
        }
      ) (import ../../../rites/_openrig-instances.nix)
    );
  };
}
