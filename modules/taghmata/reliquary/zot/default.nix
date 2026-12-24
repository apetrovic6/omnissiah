# The credentials for the Zot registry (HOM-121).
#
# Zot authenticates against one htpasswd file (bcrypt only). Every holder has
# its own generator, so adding or rotating one never touches another (the
# awscli.nix pattern: one generator per holder, stitched together):
#
#   zot-push-auth        `ci`, the owner's push user for images built by hand,
#                        and `manjo`, the personal UI/CLI login. SopsSecret
#                        `zot-push-auth` (namespace zot) with their
#                        username/password keys, for the owner to read with
#                        `kubectl get secret`; plus `htpasswd`, a clan secret
#                        with their two lines that `zot-auth` reads.
#   zot-product-<p>      one per product in ../../_products.nix: the push user
#                        `<p>-ci`, which zot lets write `<p>/**` only
#                        (apps/scriptorium/zot). A plain sops document for
#                        OpenTofu (`username`, `password`; fabricata puts them
#                        in the product repo's REGISTRY_* action secrets), and
#                        `htpasswd`, a clan secret with its line.
#   zot-auth             the combiner: no randomness, only the htpasswd lines
#                        of the generators above, joined and checked by
#                        zot-htpasswd-join (./_htpasswd-join.nix). SopsSecret
#                        `zot-auth`, key `htpasswd`: the one file zot reads.
#
# The `htpasswd` clan secrets exist because the documents are encrypted to keys
# clan does not hold (the cluster's, the owner's post-quantum one), so a
# dependent generator could not read them. They are not deployed anywhere.
#
# Owner steps (docs/manual.md "Zot push users"):
#   - Adding a product: add it to _products.nix, then `clan vars generate terra`.
#     Only the new zot-product-<p> is missing, so only it and zot-auth (its
#     dependent) run.
#   - Rotating one: `clan vars generate terra --regenerate --generator zot-product-<p>`
#     (or zot-push-auth). clan re-runs zot-auth as a dependent; the others keep
#     their values.
#   - Removing one: drop it, delete vars/shared/zot-product-<p>, then
#     `clan vars generate terra --regenerate --generator zot-auth` (nothing is
#     missing after a removal, so clan does not re-run the combiner by itself).
#   - zot-push-auth's `htpasswd` file was added after its passwords were minted,
#     and was seeded from the live Secret with `clan vars set` in the same change
#     (HOM-121). Until a var is seeded, anything that runs the generators
#     (`clan vars generate`, `clan machines update`, `build`, `install`, a flash:
#     they all run every machine's missing generators) regenerates zot-push-auth
#     and rotates ci and manjo.
#   - Never `clan vars generate --generator zot-push-auth` without meaning to
#     rotate: with --generator clan runs the full closure, --regenerate or not.
#
# Imported by the taghmata servers (modules/stc/_taghmata.nix imports
# nixosModules.reliquary), so `clan vars generate terra` creates them. Every
# generator is shared.
{ self, lib, ... }:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
  products = import ../../_products.nix;
  productGenerator = name: "zot-product-${name}";
  productGenerators = map productGenerator (lib.attrNames products);
  # Each product's name becomes a zot user, a repository prefix and a generator name.
  validName = name: builtins.match "[a-z0-9][a-z0-9-]*" name != null;
  # A secret clan file only other generators read.
  htpasswdFile = {
    secret = true;
    deploy = false;
  };
in
{
  perSystem =
    { pkgs, ... }:
    let
      join = pkgs.callPackage ./_htpasswd-join.nix { };
    in
    {
      # The combiner's assembly on fake lines: joins files with or without a
      # trailing newline and drops blank lines, and refuses a malformed line
      # (plaintext, a truncated hash, an upper-case user), a duplicate user, an
      # empty or blank-only file, a missing one, and no input at all.
      checks.zot-htpasswd-join =
        pkgs.runCommand "zot-htpasswd-join"
          {
            nativeBuildInputs = [
              join
              pkgs.apacheHttpd
            ];
          }
          ''
            set -euo pipefail
            fails() { if "$@" >/dev/null 2>&1; then echo "accepted: $*" >&2; exit 1; fi; }

            htpasswd -nbB ci not-a-secret > owners
            printf '%s' "$(htpasswd -nbB manjo not-a-secret)" >> owners  # no trailing newline
            htpasswd -nbB pilot-ci not-a-secret > pilot                  # ends in a blank line
            zot-htpasswd-join owners pilot > joined
            [ "$(wc -l < joined)" -eq 3 ]
            [ "$(cut -d: -f1 joined | tr '\n' ' ')" = "ci manjo pilot-ci " ]
            if grep -q '^$' joined; then echo "blank line kept" >&2; exit 1; fi

            fails zot-htpasswd-join owners owners
            printf 'pilot-ci:plaintext\n' > bad
            fails zot-htpasswd-join owners bad
            # A hash cut short, and a user name zot's rules could never match.
            head -n1 pilot | cut -c1-40 > truncated
            fails zot-htpasswd-join owners truncated
            sed 's/^pilot-ci:/Pilot-CI:/' pilot > uppercase
            fails zot-htpasswd-join owners uppercase
            : > empty
            fails zot-htpasswd-join owners empty
            # Blank only: not empty, but no holder line, e.g. a seed from nothing.
            printf '\n\n' > blank
            fails zot-htpasswd-join blank
            fails zot-htpasswd-join blank pilot
            fails zot-htpasswd-join owners missing
            fails zot-htpasswd-join

            touch "$out"
          '';
    };

  flake.nixosModules.reliquary =
    { pkgs, ... }:
    let
      join = pkgs.callPackage ./_htpasswd-join.nix { };
    in
    {
      assertions = lib.mapAttrsToList (name: _: {
        assertion = validName name;
        message = "reliquary/zot: product '${name}' must be lowercase letters, digits and dashes (it names a zot user and repository)";
      }) products;

      clan.core.vars.generators = self.lib.mkSopsGenerators pkgs (
        {
          zot-push-auth = {
            namespace = "zot";
            # Hex so nothing in it needs quoting in an htpasswd line or a URL.
            random.password = "-hex 32";
            random.manjopassword = "-hex 32";
            setup = ''
              htpwd="$(htpasswd -nbB ci "$password")
              $(htpasswd -nbB manjo "$manjopassword")"
              printf '%s\n' "$htpwd" > "$out/htpasswd"
              zot-htpasswd-join "$out/htpasswd" > /dev/null
            '';
            data = {
              username = "ci";
              password = "$password";
              manjo-username = "manjo";
              manjo-password = "$manjopassword";
              # What zot read before zot-auth; kept so the Secret stays as it was.
              htpasswd = "$htpwd";
            };
            extraFiles.htpasswd = htpasswdFile;
            # htpasswd comes from apache httpd utils.
            runtimeInputs = [
              pkgs.apacheHttpd
              join
            ];
          };

          zot-auth = {
            namespace = "zot";
            dependencies = [ "zot-push-auth" ] ++ productGenerators;
            setup = ''
              htpwd="$(zot-htpasswd-join ${
                lib.concatMapStringsSep " " (generator: ''"$in/${generator}/htpasswd"'') (
                  [ "zot-push-auth" ] ++ productGenerators
                )
              })"
            '';
            data.htpasswd = "$htpwd";
            runtimeInputs = [ join ];
          };
        }
        // lib.mapAttrs' (
          name: _:
          lib.nameValuePair (productGenerator name) {
            # Read by OpenTofu (fabricata), so encrypted to the owner, like the
            # other tofunix vars.
            recipient = ownerAgePq;
            random.password = "-hex 32";
            setup = ''
              htpasswd -nbB ${lib.escapeShellArg "${name}-ci"} "$password" > "$out/htpasswd"
              zot-htpasswd-join "$out/htpasswd" > /dev/null
            '';
            data = {
              username = "${name}-ci";
              password = "$password";
            };
            extraFiles.htpasswd = htpasswdFile;
            runtimeInputs = [
              pkgs.apacheHttpd
              join
            ];
          }
        ) products
      );
    };
}
