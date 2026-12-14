{
  lib,
  buildGo126Module,
}:
buildGo126Module {
  pname = "incus-reconcile";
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
  checkPhase = ''
    runHook preCheck
    CGO_ENABLED=1 go test -race -v ./...
    runHook postCheck
  '';

  meta = {
    description = "Conservative declarative reconciler for a local Incus daemon";
    mainProgram = "incus-reconcile";
    platforms = lib.platforms.linux;
  };
}
