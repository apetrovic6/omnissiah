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
      # TLS is NOT verified yet: the router starts with a self-signed
      # certificate. Once that certificate is in the repository, set
      #   ca_certificate = "${./hap-ax3-ca.crt}";
      # and drop `insecure` (docs/manual.md "MikroTik routers").
      insecure = true;
    };
  };
}
