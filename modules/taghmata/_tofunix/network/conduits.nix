# The network configuration's providers and the relic each logs in with, as in
# the estate's ../conduits.nix.
{ relic, ... }: {
  reliquary.routeros_secrets = {
    generator = "tofunix-routeros-secret";
    # The owner generates this var when the router is set up; the flake builds
    # and validates the configuration before it exists. Run from the checkout
    # root, where this path resolves.
    sourceFile = "\${path.cwd}/vars/shared/tofunix-routeros-secret/tofunix-routeros-secret/value";
  };

  provider = {
    # Decrypts the relics.
    sops.default = { };

    # The hAP ax3, over its REST API (www-ssl).
    routeros.default = {
      hosturl = relic "routeros_secrets" "hosturl";
      username = relic "routeros_secrets" "username";
      password = relic "routeros_secrets" "password";
      # The router's own CA (`hap-ca`; its key never leaves the router). The
      # certificate it signed covers the staging address and `lan.gateway`
      # (docs/manual.md "MikroTik routers").
      ca_certificate = "${./hap-ax3-ca.crt}";
    };
  };
}
