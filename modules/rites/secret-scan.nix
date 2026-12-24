# Secret scanning (docs/manual.md "Secret scanning"): gitleaks with this repository's
# rules (.gitleaks.toml, .gitleaksignore) plus the checks gitleaks can't
# express: an unencrypted clan var, a plaintext SopsSecret, an unreviewed
# rendered `kind: Secret` (_secret-scan-reviewed.json).
#
#   apps.secret-scan       `nix run .#secret-scan -- range <base> <head>`, and the
#                          rest of _secret-scan.sh's commands. The Secret scan
#                          workflow (.forgejo/workflows/secret-scan.yml) runs it
#                          on every pull request and every master push.
#   checks.secret-scan     the tree scans clean, and a self-test proves each
#                          rule still fires on generated throwaway secrets.
#                          Local fixtures also cover the push lock and render
#                          checks. Not a machine: the Machines workflow leaves
#                          it out of its build matrix.
#   packages.secret-scan   in the devshell, whose shellHook installs the git
#                          pre-push hook (modules/manufactorum/devshell.nix).
{ self, ... }:
{
  perSystem =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    let
      secret-scan = pkgs.writeShellApplication {
        name = "secret-scan";
        runtimeInputs = with pkgs; [
          config.packages.flake-ancestry
          coreutils
          diffutils
          findutils
          gitMinimal
          gitleaks
          gnugrep
          gnused
          jq
          yq-go
        ];
        text = ''
          lock_render_check=${../../rituals/check-locked-render.sh}
          ${builtins.readFile ./_secret-scan.sh}
        '';
      };
    in
    {
      packages.secret-scan = secret-scan;

      apps.secret-scan = {
        type = "app";
        meta.description = "Scan commits or the tree for secrets and unencrypted secret files";
        program = lib.getExe secret-scan;
      };

      checks.secret-scan =
        pkgs.runCommand "secret-scan"
          {
            nativeBuildInputs = [
              secret-scan
              pkgs.age
              pkgs.coreutils
              pkgs.gitMinimal
              pkgs.gnugrep
              pkgs.gnused
              pkgs.openssh
              pkgs.util-linux # script(1), for the terminal check of the lock render
            ];
          }
          ''
            export HOME=$TMPDIR
            bash ${./_secret-scan-selftest.sh} ${self}
            bash ${./_secret-scan-lock-selftest.sh} ${self}
            touch $out
          '';
    };
}
