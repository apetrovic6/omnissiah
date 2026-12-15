# The CNPG Backup CR pruner (stdlib-only Go; HOM-136).
{ lib, buildGoModule }:
buildGoModule {
  pname = "cnpg-backup-pruner";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      (lib.fileset.fileFilter (file: file.hasExt "go") ./.)
    ];
  };

  vendorHash = null;
  env.CGO_ENABLED = 0;

  preCheck = ''
    go vet ./...
  '';

  ldflags = [
    "-s"
    "-w"
  ];

  meta = {
    description = "Delete old CloudNativePG Backup objects, keeping the newest completed ones per cluster";
    mainProgram = "cnpg-backup-pruner";
    platforms = lib.platforms.linux;
  };
}
