# End-of-life dates for HOM-191 (`eol-dates`, stdlib-only Go in
# rituals/eol-dates). docs/manual.md "End-of-life tracking (HOM-191)".
#
#   packages.eol-dates   the fetcher: `eol-dates [-o FILE] slug...`
#   apps.eol-dates       `nix run .#eol-dates`: from the repository root,
#                        fetch every slug in modules/cartographa/_eol.nix into
#                        modules/cartographa/_eol-dates.json. Commit the file
#                        and re-render prod.
{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    let
      eol-dates = pkgs.buildGoModule {
        pname = "eol-dates";
        version = "0.1.0";

        src = lib.fileset.toSource {
          root = ../../rituals;
          fileset = lib.fileset.unions [
            ../../rituals/go.mod
            (lib.fileset.fileFilter (file: file.hasExt "go") ../../rituals/eol-dates)
          ];
        };
        subPackages = [ "eol-dates" ];

        vendorHash = null;
        env.CGO_ENABLED = 0;

        preCheck = ''
          go vet ./eol-dates/
        '';
        checkPhase = ''
          runHook preCheck
          go test -v ./eol-dates/
          runHook postCheck
        '';

        ldflags = [
          "-s"
          "-w"
        ];

        meta = {
          description = "Fetch end-of-life dates from endoflife.date into a JSON file";
          mainProgram = "eol-dates";
          platforms = lib.platforms.linux;
        };
      };

      # `nix` comes from the caller's PATH, as for secret-scan.
      refresh = pkgs.writeShellApplication {
        name = "eol-dates-refresh";
        runtimeInputs = [
          eol-dates
          pkgs.gitMinimal
          pkgs.jq
        ];
        text = ''
          root=$(git rev-parse --show-toplevel)
          cd "$root"
          mapfile -t slugs < <(nix eval --json -f modules/cartographa/_eol.nix slugs | jq -r '.[]')
          eol-dates -o modules/cartographa/_eol-dates.json "$@" "''${slugs[@]}"
          echo "Now: nix run .#render-prod, and commit modules/cartographa/_eol-dates.json with the render." >&2
        '';
      };
    in
    {
      packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        inherit eol-dates;
      };

      apps = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        eol-dates = {
          type = "app";
          meta.description = "Fetch end-of-life dates from endoflife.date for HOM-191";
          program = lib.getExe refresh;
        };
      };
    };
}
