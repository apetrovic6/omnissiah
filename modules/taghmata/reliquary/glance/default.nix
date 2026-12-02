{ self, ... }: {
  flake.nixosModules.reliquary =
    { lib, pkgs, ... }:
    let
      # A read-only token for a Glance widget, entered from the clipboard:
      #
      #   wl-paste -n | clan vars set luna <generator>/<prompt>
      #   clan vars generate luna --generator <generator>
      #
      # The prompt is persisted, so `clan vars generate` reuses the piped value
      # and never asks at the hidden prompt (which once mangled a long token).
      # `check` is a bash test on the value; anything else is refused, so a
      # paste with a stray newline or the wrong token never reaches the cluster.
      # Each generator is its own SopsSecret in the glance namespace: adding one
      # never re-prompts the others. apps/augur/glances mounts a Secret, and
      # emits its widget, only once the generator's file exists.
      mkTokenSecret =
        {
          prompt,
          description,
          envName,
          check,
          expected,
        }:
        {
          namespace = "glance";
          prompts.${prompt} = {
            inherit description;
            persist = true;
          };
          setup = ''
            value=''${${lib.replaceStrings [ "-" ] [ "_" ] prompt}}
            if ! [[ ${check} ]]; then
              echo "expected ${expected}, got ''${#value} characters" >&2
              exit 1
            fi
          '';
          data.${envName} = "$value";
        };
    in
    {
      clan.core.vars.generators = lib.mkMerge [
        (self.lib.mkSopsGenerators pkgs {
          # GitHub API token for the Glance `releases` widget.
          #
          # The widget polls api.github.com for ~39 repositories per refresh. The
          # unauthenticated rate limit is 60 requests/hour/IP, and a partial failure
          # makes Glance reschedule an *early* retry (now + retries^2 minutes), which
          # burns the quota further and cascades into "could not get N releases".
          # A token raises the limit to 5000/hour.
          #
          # Use a fine-grained PAT with no repos explicitly granted — public-repo
          # read is all Glance needs.
          glance-secrets = {
            namespace = "glance";
            prompts.github-token.description = "GitHub fine-grained PAT for Glance releases widget (public repo read only)";
            setup = ''
              if [ -z "$github_token" ]; then
                echo "ERROR: github-token prompt was empty; refusing to write a useless secret" >&2
                exit 1
              fi
            '';
            # The Secret key must be exactly GLANCE_GITHUB_TOKEN: the Deployment
            # consumes it via envFrom, so the key becomes the environment variable
            # name that home.yml interpolates as ''${GLANCE_GITHUB_TOKEN}.
            data.GLANCE_GITHUB_TOKEN = "$github_token";
          };

          # Pangolin organization API key (not a root key) for the Homelab
          # Pangolin card: read-only list/get of sites, clients, resources, site
          # resources, targets, resource policies, and listOrgDomains.
          glance-pangolin = mkTokenSecret {
            prompt = "api-key";
            description = "Pangolin organization API key, read-only (Glance Pangolin card)";
            envName = "GLANCE_PANGOLIN_API_KEY";
            check = ''"$value" =~ ^[A-Za-z0-9._-]{20,}$'';
            expected = "an API key of 20+ characters without whitespace";
          };

          # Home Assistant long-lived access token (a JWT) for the Homelab
          # power and temperature card.
          glance-homeassistant = mkTokenSecret {
            prompt = "token";
            description = "Home Assistant long-lived access token (Glance power/temperature card)";
            envName = "GLANCE_HOMEASSISTANT_TOKEN";
            check = ''"$value" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$'';
            expected = "a JWT (three dot-separated base64url parts)";
          };

          # forge.noosphere.uk access token, scope read:repository only, for
          # Hermes's PRs and runs there (that forge needs sign-in; the cerberus
          # forge is read anonymously).
          glance-forgejo-noosphere = mkTokenSecret {
            prompt = "token";
            description = "forge.noosphere.uk access token, read:repository only (Glance Hermes card)";
            envName = "GLANCE_NOOSPHERE_FORGE_TOKEN";
            check = ''"$value" =~ ^[0-9a-f]{40}$'';
            expected = "a Forgejo token (40 lowercase hex characters)";
          };
        })
        {
          # The persisted copies only exist to be reused by `clan vars
          # generate`. The cluster gets the values from the SopsSecrets, so they
          # are never placed on the servers.
          glance-pangolin.files.api-key.deploy = false;
          glance-homeassistant.files.token.deploy = false;
          glance-forgejo-noosphere.files.token.deploy = false;
        }
      ];
    };
}
