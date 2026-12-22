{ self, ... }:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      tofunix-s3-secrets = {
        recipient = ownerAgePq;
        # Mint the pair in Garage's own format (`GK` + 24 hex access key id,
        # 64 hex secret), the same shape the `opentofu` GarageKey uses. The
        # committed value is not regenerated on merge (HOM-97: no `validation`),
        # so the state bucket keeps working with its current key.
        setup = ''
          access_key_id="GK$(openssl rand -hex 12)"
          secret_access_key="$(openssl rand -hex 32)"
        '';
        runtimeInputs = [ pkgs.openssl ];
        # rotate: only once the `opentofu` GarageKey imports this key instead
        # of generating its own (docs/manual.md "Generated secrets (HOM-218)").
        # Do NOT `--regenerate` this var while the GarageKey still mints its own
        # key, or tofunix would use a key Garage has not granted to the state
        # bucket and `nix run .#tofunix` would fail.
        data = {
          access_key_id = "$access_key_id";
          secret_access_key = "$secret_access_key";
        };
      };
    };
  };
}
