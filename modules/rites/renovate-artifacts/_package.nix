# Disposable Renovate artifact worker suite (stdlib-only Go):
# client (`renovate-artifacts`), broker (`renovate-artifact-broker`),
# egress proxy (`renovate-artifact-egress`), and guest runner (`renovate-artifact-guest`).
{
  lib,
  buildGoModule,
  git,
}:
buildGoModule {
  pname = "renovate-artifacts-bins";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      (lib.fileset.fileFilter (file: file.hasExt "go") ./.)
    ];
  };

  vendorHash = null;

  subPackages = [
    "cmd/renovate-artifacts"
    "cmd/renovate-artifact-broker"
    "cmd/renovate-artifact-egress"
    "cmd/renovate-artifact-guest"
  ];

  env.CGO_ENABLED = 0;

  nativeCheckInputs = [ git ];

  preCheck = ''
    go vet ./...
  '';

  checkPhase = ''
    runHook preCheck
    go test -v ./...
    runHook postCheck
  '';

  ldflags = [
    "-s"
    "-w"
  ];

  meta = {
    description = "Credential-free disposable VM artifact worker binaries for omnissiah Renovate";
    platforms = lib.platforms.linux;
  };
}
