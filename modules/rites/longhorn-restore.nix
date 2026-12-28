# Bulk Longhorn volume restore and PVC rebind tool (HOM-255, stdlib-only Go in
# rituals/longhorn-restore). docs/manual.md "Longhorn bulk volume restore (HOM-255)".
#
#   packages.longhorn-restore   the binary (dry-run by default; -apply to write)
#   apps.longhorn-restore       `nix run .#longhorn-restore -- [flags]`
#
# On a cold workstation without evaluating this flake:
#   nix shell nixpkgs#go -c go run ./rituals/longhorn-restore/main.go [flags]
{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    let
      longhorn-restore = pkgs.buildGoModule {
        pname = "longhorn-restore";
        version = "0.1.0";

        src = lib.fileset.toSource {
          root = ../../rituals;
          fileset = lib.fileset.unions [
            ../../rituals/go.mod
            (lib.fileset.fileFilter (file: file.hasExt "go") ../../rituals/longhorn-restore)
          ];
        };
        subPackages = [ "longhorn-restore" ];

        vendorHash = null;
        env.CGO_ENABLED = 0;

        preCheck = ''
          go vet ./longhorn-restore/
        '';
        checkPhase = ''
          runHook preCheck
          go test -v ./longhorn-restore/
          runHook postCheck
        '';

        ldflags = [
          "-s"
          "-w"
        ];

        meta = {
          description = "Dry-run-by-default bulk restore and PVC rebind for Longhorn backups";
          mainProgram = "longhorn-restore";
          platforms = lib.platforms.linux;
        };
      };
    in
    {
      packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        inherit longhorn-restore;
      };

      apps = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        longhorn-restore = {
          type = "app";
          meta.description = "Dry-run-by-default bulk restore and PVC rebind for Longhorn backups (HOM-255)";
          program = lib.getExe longhorn-restore;
        };
      };
    };
}
