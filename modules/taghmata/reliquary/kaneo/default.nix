# Kaneo's secrets.
#
# kaneo-auth: Better Auth's AUTH_SECRET for Kaneo on the cluster
# (nixidy/apps/cogitator/kaneo), as a SopsSecret. It is a prompt, not a random
# value: it carries over the AUTH_SECRET cerberus generated
# (kaneo-secrets/kaneo.env), so whatever Better Auth signed or encrypted with it
# stays readable after the move. The README section "Kaneo on the cluster" has
# the exact commands and the hash check.
#
# kaneo-s3-key: S3 credentials for Kaneo's upload bucket on the `garage-main`
# cluster.
#
# Kaneo ran on cerberus, OUTSIDE the k8s cluster, so the usual flow (operator
# mints a key -> Secret -> reflector -> app namespace) did not reach it. This
# inverts it: the key pair is generated here and *imported* into Garage via
# `GarageKey.spec.importKey.secretRef` (garage.keys.kaneo in
# nixidy/apps/cogitator/kaneo), so both sides are fed from one clan var and
# nothing has to be copied by hand. Kaneo on the cluster gets the same pair from
# the operator's Secret (kaneo-s3-secret-key), so a rollback to cerberus keeps
# working credentials. Once cerberus no longer runs Kaneo, the import can go and
# the operator can mint the key, as for every in-cluster app.
#
# Two outputs:
#   - kaneo-s3-key  (non-secret) sops-encrypted SopsSecret, read into the
#                   garage-operator app with builtins.readFile
#   - kaneo-s3.env  (secret)     env file for the container + CORS unit on
#                                cerberus, which imports this module from
#                                machines/cerberus/kaneo.nix
{ self, config, ... }:
let
  ageKey = config.noosphere.agePublicKey;
  fileName = "kaneo-s3-key";
  envFile = "kaneo-s3.env";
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
          # Persisted, so the value can be piped in with `clan vars set` (README
          # "Kaneo on the cluster") and `clan vars generate` reuses it without
          # asking. Nothing is ever typed or pasted at a hidden prompt.
          prompts.auth-secret = {
            description = "AUTH_SECRET of the cerberus Kaneo (from kaneo-secrets/kaneo.env), 64 hex characters";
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
      }
    ];
  };

  flake.nixosModules.reliquary-kaneo = { pkgs, ... }: {
    clan.core.vars.generators.${fileName} = {
      share = true;

      files.${fileName}.secret = false;
      files.${envFile} = {
        secret = true;
        mode = "0400";
      };

      runtimeInputs = [
        pkgs.coreutils
        pkgs.openssl
        pkgs.sops
      ];

      script = ''
        set -euo pipefail

        # Garage's own format (src/model/key_table.rs): "GK" + 24 hex chars from
        # 12 random bytes, secret = 64 hex chars from 32 random bytes.
        access_key_id="GK$(openssl rand -hex 12)"
        secret_access_key="$(openssl rand -hex 32)"

        # Both spellings: S3_* is what Kaneo reads, AWS_* is what the aws CLI in
        # kaneo-s3-cors.service reads. One file serves both.
        cat > "$out/${envFile}" <<EOF
        S3_ACCESS_KEY_ID=$access_key_id
        S3_SECRET_ACCESS_KEY=$secret_access_key
        AWS_ACCESS_KEY_ID=$access_key_id
        AWS_SECRET_ACCESS_KEY=$secret_access_key
        EOF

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
  };
}
