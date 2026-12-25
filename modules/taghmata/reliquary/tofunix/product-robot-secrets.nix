# One generated secret per Harbor push robot. No repo gets it any more: the
# products publish to zot (HOM-121), and the robots stay until Harbor is
# retired. DAViCal has no forge wiring: its image is pushed by the cutover operator.
#
# A sops-encrypted YAML file that the tofunix sops provider decrypts, so the var file itself
# is not a clan secret.
{
  self,
  lib,
  ...
}:
let
  inherit (import ../../../cartographa/_cartographa.nix) ownerAgePq;
  projects = (import ../../_products.nix) // {
    davical = { };
  };
in
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs (
      lib.mapAttrs' (
        name: _:
        lib.nameValuePair "tofunix-harbor-robot-${name}" {
          recipient = ownerAgePq;
          # Harbor refuses a robot secret without an upper-case letter, a lower-case letter and
          # a digit, so draw until one has all three.
          setup = ''
            while :; do
              password="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 32)"
              if printf '%s' "$password" | grep -q '[A-Z]' \
                && printf '%s' "$password" | grep -q '[a-z]' \
                && printf '%s' "$password" | grep -q '[0-9]'; then
                break
              fi
            done
          '';
          data.robot_secret = "$password";
          runtimeInputs = [
            pkgs.openssl
            pkgs.gnugrep
          ];
        }
      ) projects
    );
  };
}
