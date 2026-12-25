{
  lib,
  config,
  ...
}:
let
  cartographa = import ../cartographa/_cartographa.nix;
  ci = import ../rites/_ci-slots.nix { };

  # `resolvers` is not optional here. After writing the _acme-challenge TXT
  # to Cloudflare, certmagic looks up the zone's authoritative nameservers
  # through the *host* resolver and polls those for the record. On cerberus
  # that lookup hits its own DNS (Blocky on cerberus), which answers
  # ugalabugala.org split-horizon (`dig A ugalabugala.org` from cerberus
  # answers cerberus itself, not the public VPS the Cloudflare record lives
  # on), so it polls a server the record will never appear on and every
  # issuance dies with "timed out waiting for record to fully propagate". It
  # looked intermittent rather than broken only because systemd-resolved
  # sometimes picked an upstream instead.
  # Pinning public resolvers keeps the propagation check off split-horizon
  # DNS entirely.
  labTls = ''
    tls {
          dns cloudflare {$CLOUDFLARE_API_TOKEN}
          resolvers 1.1.1.1 1.0.0.1
    }
  '';
in
{
  flake.lib = {
    # Existing consumers publish these addresses in DNS and SSH aliases.
    hosts = builtins.removeAttrs cartographa.hosts cartographa.pendingCutover;

    # The network chart and the vars store, see modules/cartographa.
    inherit (cartographa)
      lan
      vips
      dhcpLeases
      vars
      lab
      obsidian
      backup
      disks
      eol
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
