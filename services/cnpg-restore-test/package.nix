# The CNPG restore test (stdlib-only Go; HOM-174).
{ lib, buildGoModule }:
buildGoModule {
  pname = "cnpg-restore-test";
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
    description = "Restore a CloudNativePG backup into a throwaway cluster, check it and delete it";
    mainProgram = "cnpg-restore-test";
    platforms = lib.platforms.linux;
  };
}
