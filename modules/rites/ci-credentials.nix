# The CI upload credentials: the key that signs what CI builds, and the netrc
# for ncps' /upload. Declared only on machines that upload, because whatever
# declares a generator gets its secret deployed: the dispatcher host of trusted
# nix-eph jobs (_forgejo-ephemeral-trusted.nix) sets `enable`.
#
# CI signing key, shared by every machine that uploads. ncps (taghmata nixidy
# apps/scriptorium/ncps) accepts a PUT only when the narinfo carries this key's
# signature, so it doubles as the upload credential. Separate from ncps' own
# serving key: a leaked CI key can push into the cache, but cannot forge ncps'
# signature on upstream paths. ncps reads the public key straight from
# vars/shared/${generator}, so renaming the generator means updating that path
# too.
#
# Basic auth on /upload: the `ncps-upload-auth` generator lives with the
# Traefik side in taghmata/reliquary/ncps (nixosModules.reliquary-ncps-upload), which
# this module imports. Only the push hooks get the netrc, not nix as a whole.
{ self, ... }:
let
  generator = "nix-ci-signing-key";
  # `<name>-<n>`: bump the suffix with every rotation (`-1` until HOM-32 PR 15,
  # docs/manual.md "Rotate the CI keys"), so a narinfo's `Sig:` shows which key signed
  # it. No client trusts this key and ncps needs no overlap: ncps checks it
  # only on upload and adds its own signature, the one clients trust, so
  # cached paths signed by an older key keep substituting.
  ciKeyName = "ci.noosphere.uk-2";
in
{
  flake.nixosModules.ci-credentials = {
    # With a key, the module system loads this once however many modules
    # import it; without one, a second import would declare its options twice.
    key = "omnissiah#nixosModules.ci-credentials";
    imports = [
      self.nixosModules.reliquary-ncps-upload
      (
        {
          config,
          lib,
          pkgs,
          ...
        }:
        let
          cfg = config.services.imperium.ciCredentials;
          gens = config.clan.core.vars.generators;
        in
        {
          options.services.imperium.ciCredentials = {
            enable = lib.mkEnableOption "the CI signing key and ncps upload netrc on this machine";
            signingKey = lib.mkOption {
              type = lib.types.str;
              readOnly = true;
              default = gens.${generator}.files."key".path;
              defaultText = lib.literalExpression ''config.clan.core.vars.generators.${generator}.files."key".path'';
              description = "Deployed path of the CI signing key. Root-only; read it through systemd LoadCredential.";
            };
            ncpsNetrc = lib.mkOption {
              type = lib.types.str;
              readOnly = true;
              default = gens.ncps-upload-auth.files.netrc.path;
              defaultText = lib.literalExpression "config.clan.core.vars.generators.ncps-upload-auth.files.netrc.path";
              description = "Deployed path of the netrc for ncps' /upload. Root-only, like the key.";
            };
          };

          config = lib.mkIf cfg.enable {
            clan.core.vars.generators.${generator} = {
              share = true;
              files."key".secret = true;
              files."key.pub".secret = false;
              runtimeInputs = [ pkgs.nix ];
              script = ''
                nix-store --generate-binary-cache-key ${ciKeyName} "$out/key" "$out/key.pub"
              '';
            };
          };
        }
      )
    ];
  };
}
