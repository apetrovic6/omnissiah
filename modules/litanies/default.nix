{
  lib,
  config,
  ...
}:
let
  cartographa = import ../cartographa/_cartographa.nix;
  ci = import ../rites/_ci-slots.nix { };

  # Use public resolvers for ACME propagation: Cerberus's split-horizon DNS
  # serves the lab zone locally and never sees the Cloudflare challenge TXT.
  labTls = ''
    tls {
          dns cloudflare {$CLOUDFLARE_API_TOKEN}
          resolvers 1.1.1.1 1.0.0.1
    }
  '';
in
{
  flake.lib = {
    # The network chart and the vars store, see modules/cartographa.
    inherit (cartographa)
      lan
      hosts
      vips
      vars
      lab
      obsidian
      ;

    # The nix-eph fleet settings and slot inventory.
    ciDispatcher = ci.dispatcher;
    ciSlots = ci.hosts;
    ciNodes = ci.nodes;
    ciGuard = ci.guard;
    inherit (ci) sccacheCiKey;

    # Generators for sops-encrypted cluster and OpenTofu secrets, see
    # ./_sops-generators.nix.
    mkSopsGenerators = import ./_sops-generators.nix {
      inherit lib;
      ageKey = config.noosphere.agePublicKey;
    };

    # The options shared by every `services.imperium.<name>` wrapper, see
    # ./_imperium-service.nix.
    mkImperiumService = import ./_imperium-service.nix;

    mkDomain = subdomain: "${subdomain}.{$LAB_DOMAIN}";

    mkRevProxyVHost =
      {
        port,
        host ? "localhost",
      }:
      ''
        reverse_proxy "http://${host}:${toString port}"
      ''
      + labTls;

    mkRedirectVHost =
      destination:
      ''
        header Cache-Control "no-store"
        redir ${destination}{uri} 307
      ''
      + labTls;
  };
}
