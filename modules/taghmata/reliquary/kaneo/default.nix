# Existing Kaneo Better Auth secret and imported Garage key. Keep their values
# across the Cerberus retirement: rotating either can invalidate signed data.
# Since HOM-107 (2026-12-12) the SopsSecret this var renders is no longer deployed: the
# native GarageKey kaneo/kaneo already holds the imported key ID and owns the app Secret.
# The var stays as the disaster-recovery copy of the key pair (docs/manual.md "Garage keys").
{ self, config, ... }:
let
  ageKey = config.noosphere.agePublicKey;
  fileName = "kaneo-s3-key";
  # Name of the SopsSecret-backed Secret the operator imports FROM. Deliberately
  # not "kaneo": that is the GarageKey's own name, and the operator writes its
  # own Secret under that name.
  importSecret = "kaneo-s3-import";
in
{
  # Imported by the taghmata servers, so `clan vars generate terra` runs it.
  flake.nixosModules.reliquary = { lib, pkgs, ... }: {
    clan.core.vars.generators = lib.mkMerge [
      (self.lib.mkSopsGenerators pkgs {
        kaneo-auth = {
          namespace = "kaneo";
          # Persist the existing value so regeneration doesn't rotate it.
          prompts.auth-secret = {
            description = "Existing Kaneo AUTH_SECRET, 64 hex characters";
            persist = true;
          };
          # cerberus generated it with `openssl rand -hex 32`. Refuse anything
          # else, such as a value piped in with the `AUTH_SECRET=` prefix still
          # on, or an empty one from a `clan vars get` that failed.
          setup = ''
            if ! [[ "$auth_secret" =~ ^[0-9a-f]{64}$ ]]; then
              echo "kaneo-auth: expected 64 lowercase hex characters, got ''${#auth_secret} characters" >&2
              exit 1
            fi
          '';
          data.auth-secret = "$auth_secret";
        };
      })
      {
        # The persisted copy only exists to be reused. The cluster gets the value
        # from the SopsSecret, so it is never placed on the servers.
        kaneo-auth.files.auth-secret.deploy = false;
        # Do not --regenerate kaneo-s3-key. GarageKey snapshots the imported
        # credentials on creation; regenerating this Secret won't rotate the key.
        ${fileName} = {
          share = true;
          files.${fileName} = {
            secret = false;
            deploy = false;
          };

          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
            pkgs.sops
          ];

          script = ''
            set -euo pipefail

            # Keep Garage's `GK` + 24 hex character access key ID format.
            access_key_id="GK$(openssl rand -hex 12)"
            secret_access_key="$(openssl rand -hex 32)"

            sops encrypt \
              --age "${ageKey}" \
              --encrypted-suffix "Templates" \
              --input-type yaml --output-type yaml \
              /dev/stdin > "$out/${fileName}" <<EOF
            apiVersion: isindir.github.com/v1alpha3
            kind: SopsSecret
            metadata:
              name: ${importSecret}
              namespace: garage-operator
            spec:
              secretTemplates:
                - name: ${importSecret}
                  type: Opaque
                  stringData:
                    access-key-id: "$access_key_id"
                    secret-access-key: "$secret_access_key"
            EOF
          '';
        };
      }
    ];
  };
}
