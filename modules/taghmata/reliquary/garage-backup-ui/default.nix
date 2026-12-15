{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      garage-backup-ui-jwt-token-secret = {
        namespace = "garage-operator";
        # Written to a file first so the PEM keeps its line breaks.
        setup = ''
          tmp="$(mktemp -d)"
          trap 'rm -rf "$tmp"' EXIT
          openssl genpkey -algorithm ED25519 -out "$tmp/jwt-key.pem"
        '';
        data."jwt-key.pem" = ''$(cat "$tmp/jwt-key.pem")'';
        runtimeInputs = [ pkgs.openssl ];
      };

      # The OIDC client secret used to be prompted here; it is now written by
      # OpenTofu, which owns the Pocket ID client and its Secret
      # (modules/taghmata/_tofunix/pharos/clients.nix `garage_backup_ui`).
    };
  };
}
