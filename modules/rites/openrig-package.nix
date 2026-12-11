# The OpenRig package (docs/manual.md "OpenRig"), built from the @openrig/cli npm
# tarball (_openrig/package.nix). The microVM guests run it (_openrig/guest.nix;
# checks.openrig-guest, in manufactorum/checks.nix, boots that part).
#
#   packages.openrig        `rig`, `openrig-tui`, and the daemon under
#                           lib/node_modules/@openrig/cli
#   checks.openrig-doctor   `rig doctor --json` in a throwaway HOME: the
#                           daemon and UI dist are found from the read-only store
#   apps.openrig-bump       `nix run .#openrig-bump -- <version>`
{
  perSystem =
    {
      pkgs,
      lib,
      system,
      ...
    }:
    let
      openrig = pkgs.callPackage ./_openrig/package.nix { };

      openrig-bump = pkgs.writeShellApplication {
        name = "openrig-bump";
        # nix and git come from the caller's PATH.
        runtimeInputs = with pkgs; [
          coreutils
          curl
          gnutar
          gzip
          jq
          # npm 11; see bump.sh.
          nodejs_24
          prefetch-npm-deps
        ];
        text = builtins.readFile ./_openrig/bump.sh;
      };
      # The only system it is built and checked on (the guests run there).
      only = lib.optionalAttrs (system == "x86_64-linux");
    in
    {
      packages = only { inherit openrig; };

      apps = only {
        openrig-bump = {
          type = "app";
          meta.description = "Point the OpenRig package at another @openrig/cli release";
          program = lib.getExe openrig-bump;
        };
      };

      # Only the two rows about the install itself are asserted. The rest
      # describe the machine, not the package, and fail, warn or skip in a
      # build sandbox by design: claude_install and codex_install fail (no
      # harness on PATH, so the auth rows skip), no daemon answers, no login
      # shell finds `rig`. With a row failing, doctor exits 1, so the exit
      # code is only checked to be 0 or 1. The full table is in the build log
      # and in $out.
      checks = only {
        openrig-doctor =
          pkgs.runCommand "openrig-doctor"
            {
              nativeBuildInputs = [
                openrig
                pkgs.jq
              ];
            }
            ''
              export HOME=$TMPDIR/home
              mkdir -p "$HOME"
              status=0
              rig doctor --json >doctor.json || status=$?
              if [ "$status" -gt 1 ]; then
                cat doctor.json
                echo "rig doctor exited $status" >&2
                exit 1
              fi
              jq -r '.checks[] | "\(.status)\t\(.name)\t\(.message)"' doctor.json
              for row in daemon_dist ui_dist; do
                jq -e --arg row "$row" \
                  '[.checks[] | select(.name == $row)] | length == 1 and .[0].status == "pass"' \
                  doctor.json >/dev/null || {
                  echo "rig doctor: $row did not pass" >&2
                  exit 1
                }
              done
              cp doctor.json $out
            '';
      };
    };
}
