{
  lib,
  config,
  ...
}:
let
  cartographa = import ../cartographa/_cartographa.nix;
  ci = import ../rites/_ci-slots.nix { };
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

    # The S3 CORS policy for Kaneo's attachments bucket (Garage `kaneo`), shared
    # by both writers: cerberus' kaneo-s3-cors.service and the cluster's
    # kaneo-s3-cors PostSync Job. Each replaces the whole policy, so they must
    # agree. One rule PER ORIGIN: with several origins in one rule's
    # AllowedOrigins, Garage answers a matching preflight with the whole list
    # comma-joined in one Access-Control-Allow-Origin header, which browsers
    # reject, so uploads and downloads break on every host.
    # checks.kaneo-cors-one-origin-per-rule guards both rendered policies.
    mkKaneoCorsConfig = origins: {
      CORSRules = map (origin: {
        AllowedHeaders = [ "*" ];
        AllowedMethods = [
          "GET"
          "PUT"
          "HEAD"
        ];
        AllowedOrigins = [ origin ];
        ExposeHeaders = [ "ETag" ];
        MaxAgeSeconds = 3000;
      }) origins;
    };

    # `resolvers` is not optional here. After writing the _acme-challenge TXT
    # to Cloudflare, certmagic looks up the zone's authoritative nameservers
    # through the *host* resolver and polls those for the record. On cerberus
    # that lookup hits its own Technitium, which holds ugalabugala.org as a
    # primary zone (`dig NS ugalabugala.org` -> `cerberus.`, not the two
    # clint/simone.ns.cloudflare.com), so it polls a server the record will
    # never appear on and every issuance dies with "timed out waiting for
    # record to fully propagate". It looked intermittent rather than broken
    # only because systemd-resolved sometimes picked an upstream instead.
    # Pinning public resolvers keeps the propagation check off split-horizon
    # DNS entirely.
    mkRevProxyVHost =
      {
        port,
        host ? "localhost",
      }:
      ''
        reverse_proxy "http://${host}:${toString port}"
        tls {
              dns cloudflare {$CLOUDFLARE_API_TOKEN}
              resolvers 1.1.1.1 1.0.0.1
        }
      '';
  };
}
