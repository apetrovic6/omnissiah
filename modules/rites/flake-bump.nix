# A manual flake bump, ready to push (docs/manual.md "Bumping the flake by hand").
#
#   apps.flake-bump       `nix run .#flake-bump -- [--ancestry-exception VALUE]...
#                         [input ...]`: update the lock,
#                         check its ancestry, commit the lock, the regenerated CRD
#                         options and the prod render separately, then run the
#                         pre-push hook's lock check on the result.
#   packages.flake-bump   in the devshell (modules/manufactorum/devshell.nix).
#
# It runs the bot's update and the hook's regeneration commands from store
# copies of rituals/machines-flake-update.sh and rituals/check-locked-render.sh,
# so the three can't drift. Tests: rituals/flake-bump_test.go, in
# packages.machines-producer-tests, which also builds this package (shellcheck)
# and runs its --help.
{ ... }:
{
  perSystem =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    let
      flake-bump = pkgs.writeShellApplication {
        name = "flake-bump";
        # `nix` comes from the caller's PATH, as for secret-scan.
        runtimeInputs = [
          config.packages.flake-ancestry
        ]
        ++ (with pkgs; [
          coreutils
          gitMinimal
          gnugrep
          gnused
          jq
        ]);
        text = ''
          lock_render_check=${../../rituals/check-locked-render.sh}
          flake_update=${../../rituals/machines-flake-update.sh}
          ${builtins.readFile ../../rituals/flake-bump.sh}
        '';
      };
    in
    {
      packages.flake-bump = flake-bump;

      apps.flake-bump = {
        type = "app";
        meta.description = "Bump flake inputs and commit the lock, CRD options and prod render, ready to push";
        program = lib.getExe flake-bump;
      };
    };
}
