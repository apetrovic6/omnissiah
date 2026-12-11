# Secrets for Obsidian sync (HOM-53; docs/manual.md "Obsidian sync"): the CouchDB in
# the cluster (nixidy apps/cogitator/obsidian) and, for the vaults an agent
# gets, the sync daemons on stygies.
#
# Imported by stygies, the machine whose daemons consume the agent vaults'
# secrets, so `clan vars generate stygies` creates all of them. Every generator
# is shared, as for reliquary-kaneo.
#
#   obsidian-couchdb-admin       SopsSecret `couchdb-admin` (namespace
#                                obsidian): the server admin, its cookie secret
#                                and the Erlang cookie the chart requires. Read
#                                it from the cluster when you need it (docs/manual.md).
#   obsidian-vault-<name>        One per vault in cartographa/_obsidian.nix, the
#                                CouchDB login. Safe to rotate (--regenerate):
#     obsidian-vault-<name>      SopsSecret `couchdb-vault-<name>`: the vault's
#                                CouchDB user, password and database, for the
#                                bootstrap Job.
#     password                   The same password. Deployed to stygies only for
#                                an agent vault; `personal` keeps it in the vars
#                                store for livesync-setup-uri alone.
#   obsidian-vault-<name>-e2ee   Agent vaults only: the E2EE passphrase (also
#                                used for path obfuscation) and the LiveSync ID
#                                recovery code (`sls-id-v1:` + 32 random bytes
#                                in hex, the format generate_setup_uri.ts makes).
#                                NEVER regenerate it: a new passphrase or ID key
#                                cannot read the vault. Its own generator so that
#                                rotating the CouchDB password can't touch it. A
#                                vault without an agent has neither: its
#                                passphrase and ID code live only in Bitwarden.
#
# Hex everywhere: the values end up in JSON, shell and Basic auth, and need no
# quoting in any of them.
#
# Deployed files are root-only for now. The stygies sync daemons (HOM-53 PR 2)
# take them over.
{ self, config, ... }:
let
  inherit (self.lib.obsidian) host vaults;
  inherit (config.noosphere) domain;
  # Where the generators are declared, so where `clan vars get` finds them.
  machine = "stygies";
  isAgentVault = vault: vault.agent != null;
in
{
  flake.nixosModules.reliquary-obsidian =
    { lib, pkgs, ... }:
    let
      secretFile = deploy: {
        secret = true;
        mode = "0400";
        inherit deploy;
      };

      login =
        name: vault:
        lib.recursiveUpdate
          (self.lib.mkSopsGenerators pkgs {
            "obsidian-vault-${name}" = {
              namespace = "obsidian";
              secretName = "couchdb-vault-${name}";
              random.password = "-hex 32";
              setup = ''
                printf '%s' "$password" > "$out/password"
              '';
              data = {
                username = "livesync-${name}";
                password = "$password";
                database = "vault-${name}";
              };
            };
          })
          {
            "obsidian-vault-${name}".files.password = secretFile (isAgentVault vault);
          };

      e2ee = name: {
        "obsidian-vault-${name}-e2ee" = {
          share = true;
          files = {
            passphrase = secretFile true;
            id-key = secretFile true;
          };
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          script = ''
            set -euo pipefail
            printf '%s' "$(openssl rand -hex 32)" > "$out/passphrase"
            printf 'sls-id-v1:%s' "$(openssl rand -hex 32)" > "$out/id-key"
          '';
        };
      };
    in
    {
      clan.core.vars.generators = lib.mkMerge (
        [
          (self.lib.mkSopsGenerators pkgs {
            obsidian-couchdb-admin = {
              namespace = "obsidian";
              secretName = "couchdb-admin";
              random = {
                password = "-hex 32";
                cookie = "-hex 32";
                erlang = "-hex 32";
              };
              # The key names the chart reads (extraSecretName).
              data = {
                adminUsername = "admin";
                adminPassword = "$password";
                cookieAuthSecret = "$cookie";
                erlangCookie = "$erlang";
              };
            };
          })
        ]
        ++ lib.mapAttrsToList login vaults
        ++ map e2ee (lib.attrNames (lib.filterAttrs (_: isAgentVault) vaults))
      );
    };

  # `nix run .#livesync-setup-uri -- [--first-device] [--new-id] <vault>`, from
  # the repository root (clan finds the vars there): a Self-hosted LiveSync
  # Setup URI for one vault, for docs/manual.md "Obsidian sync". It runs the plugin's
  # own generator (utils/setup/generate_setup_uri.ts at the release tag below)
  # with upstream's lockfile, so Deno fetches its one npm dependency (Commonlib)
  # checked against the lock's integrity hashes, into ~/.cache/livesync-setup-uri.
  #
  #   --first-device  The URI logs in as the CouchDB server admin (read from the
  #                   cluster with kubectl) instead of the vault user. Only for
  #                   the device that sets up the remote: LiveSync's "rebuild"
  #                   deletes and recreates the database, which CouchDB allows
  #                   only a server admin. Replace it with a normal URI right
  #                   after (docs/manual.md).
  #   --new-id        Only for a vault without an agent, and only for its very
  #                   first setup: let the generator make a new ID key. Without
  #                   it the ID recovery code is required, so a missing one fails
  #                   instead of quietly giving a device a different key.
  #
  # Patched to carry `syncMaxSizeInMB: 20` (Settings > Selector > Normal Files
  # > Maximum file size): every device set up from a URI skips files over
  # 20 MiB, in both directions. Upstream's URI leaves the plugin default (50).
  #
  # Prints the Setup URI, its one-time passphrase, and the ID recovery code.
  # The output holds secrets: run it in your own terminal, not in a logged one.
  perSystem =
    {
      pkgs,
      lib,
      inputs',
      ...
    }:
    let
      src = pkgs.fetchFromGitHub {
        owner = "vrtmrz";
        repo = "obsidian-livesync";
        tag = "1.0.53";
        sparseCheckout = [
          "utils/setup"
          "utils/flyio"
        ];
        hash = "sha256-nG/1qhtoSdrWdA0LlX86FuvZW/OPxZIw2DPN8U5qcvA=";
      };
      generator = pkgs.runCommand "livesync-setup-uri-src" { } ''
        cp -r ${src}/utils "$out"
        chmod -R u+w "$out"
        substituteInPlace "$out/setup/generate_setup_uri.ts" \
          --replace-fail '    syncAfterMerge: true,' \
                         '    syncAfterMerge: true,
            syncMaxSizeInMB: 20,'
      '';
      names = lib.concatStringsSep "|" (lib.attrNames vaults);
      agentVaults = lib.concatStringsSep "|" (lib.attrNames (lib.filterAttrs (_: isAgentVault) vaults));
    in
    {
      # The patched generator itself: checks.obsidian-vaults sets its devices up
      # with it, so the daemons are compared with what real devices get.
      legacyPackages.livesync-setup-uri-generator = generator;

      packages.livesync-setup-uri = pkgs.writeShellApplication {
        name = "livesync-setup-uri";
        runtimeInputs = [
          inputs'.clan-core.packages.clan-cli
          pkgs.deno
          pkgs.kubectl
          pkgs.coreutils
        ];
        text = ''
          usage() {
            echo "usage: livesync-setup-uri [--first-device] [--new-id] <${names}>" >&2
            exit 1
          }
          first_device=false
          new_id=false
          vault=""
          while [ "$#" -gt 0 ]; do
            case "$1" in
              --first-device) first_device=true ;;
              --new-id) new_id=true ;;
              ${names}) [ -z "$vault" ] || usage; vault="$1" ;;
              *) usage ;;
            esac
            shift
          done
          [ -n "$vault" ] || usage

          var() { clan vars get ${machine} "$1" </dev/null; }
          valid_id() { [[ "$1" =~ ^sls-id-v1:[0-9a-f]{64}$ ]]; }

          export LIVESYNC_HOST="https://${host}.${domain}"
          export LIVESYNC_DB="vault-$vault"
          if "$first_device"; then
            secret() {
              kubectl --context default -n obsidian get secret couchdb-admin -o "jsonpath={.data.$1}" | base64 -d
            }
            LIVESYNC_USER="$(secret adminUsername)"
            LIVESYNC_PASS="$(secret adminPassword)"
            [ -n "$LIVESYNC_USER" ] && [ -n "$LIVESYNC_PASS" ] || { echo "could not read couchdb-admin from the cluster" >&2; exit 1; }
            echo "This URI logs in as the CouchDB server ADMIN. Use it on the first device only, then replace it (docs/manual.md)." >&2
          else
            LIVESYNC_USER="livesync-$vault"
            LIVESYNC_PASS="$(var "obsidian-vault-$vault/password")"
          fi
          export LIVESYNC_USER LIVESYNC_PASS

          case "$vault" in
            ${agentVaults})
              "$new_id" && { echo "--new-id: $vault's ID key is a clan var (obsidian-vault-$vault-e2ee)" >&2; exit 1; }
              LIVESYNC_PASSPHRASE="$(var "obsidian-vault-$vault-e2ee/passphrase")"
              id_recovery_code="$(var "obsidian-vault-$vault-e2ee/id-key")"
              ;;
            *)
              # This vault's passphrase and ID code live only in Bitwarden: typed
              # here or piped in, one per line (the ID code not with --new-id).
              [ -t 0 ] && printf 'E2EE passphrase for %s (from Bitwarden): ' "$vault" >&2
              IFS= read -rs LIVESYNC_PASSPHRASE || true
              [ -t 0 ] && echo >&2
              id_recovery_code=""
              if ! "$new_id"; then
                [ -t 0 ] && printf 'ID recovery code (sls-id-v1:..., from Bitwarden): ' >&2
                IFS= read -rs id_recovery_code || true
                [ -t 0 ] && echo >&2
              fi
              [ -n "$LIVESYNC_PASSPHRASE" ] || { echo "empty passphrase" >&2; exit 1; }
              if "$new_id"; then
                echo "--new-id: generating a NEW ID key. Store the printed code in Bitwarden; every other device needs it." >&2
              elif [ -z "$id_recovery_code" ]; then
                echo "no ID recovery code: give the one from Bitwarden, or --new-id for the vault's very first setup" >&2
                exit 1
              fi
              ;;
          esac
          if [ -n "$id_recovery_code" ]; then
            valid_id "$id_recovery_code" || { echo "the ID recovery code is not sls-id-v1: followed by 64 hex digits" >&2; exit 1; }
            export id_recovery_code
          fi
          export LIVESYNC_PASSPHRASE

          export DENO_DIR="''${XDG_CACHE_HOME:-$HOME/.cache}/livesync-setup-uri/deno"
          exec deno run --minimum-dependency-age=0 \
            --config=${generator}/flyio/deno.jsonc --frozen --lock=${generator}/flyio/deno.lock \
            --allow-env ${generator}/setup/generate_setup_uri.ts
        '';
      };
    };
}
