# Off-site backup credentials for Garage (HOM-250, HOM-263).
#
# One independent shared generator per secret holder, so adding a new cluster
# or rotating one key never touches the others:
#
#   garage-offsite-crypt       rclone crypt `password` and `password2` (salt),
#                              sops-encrypted to `ownerAgePq` only. Never goes
#                              to the cluster. Irrecoverable if lost: write the
#                              decrypted pair (and `AGE-SECRET-KEY-PQ-1...`)
#                              into the offline kit (docs/runbooks/bootstrap.md).
#   garage-<c>-offsite-ro      one per cluster in cartographa.backup.garage.clusters
#                              (`garage-main-offsite-ro`, `garage-backup-offsite-ro`).
#                              Mints one Garage-format key pair (`GK` + 24 hex /
#                              64 hex) and writes two sops-encrypted files:
#                                - `garage-<c>-offsite-ro`: SopsSecret
#                                  `garage-<c>-offsite-ro-import` (namespace
#                                  `garage-operator`), encrypted to the cluster
#                                  age key for GarageKey import.
#                                - `owner-creds`: plain YAML (`access_key_id`,
#                                  `secret_access_key`), encrypted to `ownerAgePq`
#                                  so the owner can populate manjaca's
#                                  `/volume1/borg/rclone/rclone.conf`.
#
# Imported by the taghmata servers (`modules/stc/_taghmata.nix` imports
# `nixosModules.reliquary`), so `clan vars generate terra --generator <name>`
# generates each independently.
#
# Rotation caveats:
# - Never `--regenerate` `garage-offsite-crypt`: changing the crypt password or
#   salt makes existing Koofr ciphertext unreadable without the old pair.
# - Do not `--regenerate` `garage-<c>-offsite-ro` alone: `GarageKey.spec.importKey`
#   is immutable on the live CR and snapshots credentials once on creation, so
#   rotation requires deleting and recreating the GarageKey and updating
#   manjaca's `rclone.conf`.
{ self, lib, ... }:
let
  cartographa = import ../../../cartographa/_cartographa.nix;
  inherit (cartographa) ownerAgePq;
  garageCfg = cartographa.backup.garage;
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs (
      {
        ${garageCfg.cryptGenerator} = {
          # Only the owner's workstation decrypts this (to seed manjaca's
          # rclone.conf and for disaster recovery from Koofr), so post-quantum
          # only (HOM-248). Never deployed to any host or to the cluster.
          recipient = ownerAgePq;
          random.password = "-hex 32";
          random.password2 = "-hex 32";
          data = {
            password = "$password";
            password2 = "$password2";
          };
        };
      }
      // lib.mapAttrs' (
        _: cluster:
        lib.nameValuePair cluster.generatorName {
          namespace = "garage-operator";
          secretName = cluster.importSecret;
          # Garage's own format (src/model/key_table.rs): "GK" + 24 hex chars
          # from 12 random bytes, secret = 64 hex chars from 32 random bytes.
          setup = ''
            access_key_id="GK$(openssl rand -hex 12)"
            secret_access_key="$(openssl rand -hex 32)"

            jq -n --arg id "$access_key_id" --arg sk "$secret_access_key" \
              '{access_key_id: $id, secret_access_key: $sk}' \
              | sops encrypt \
                --age ${lib.escapeShellArg ownerAgePq} \
                --input-type json --output-type yaml \
                /dev/stdin > "$out/owner-creds"
          '';
          data = {
            access-key-id = "$access_key_id";
            secret-access-key = "$secret_access_key";
          };
          extraFiles.owner-creds = {
            secret = false;
            deploy = false;
          };
          runtimeInputs = [ pkgs.openssl ];
        }
      ) garageCfg.clusters
    );
  };
}
