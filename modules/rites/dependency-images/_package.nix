# PR dependency image verifier (`dependency-images`, stdlib-only Go) invoked by
# rituals/dependency-checks.sh to inspect changed upstream image references.
{
  lib,
  buildGoModule,
  makeWrapper,
  git,
  skopeo,
  yq-go,
}:
buildGoModule {
  pname = "dependency-images";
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

  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [
    git
    yq-go
  ];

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

  postInstall = ''
    wrapProgram "$out/bin/dependency-images" \
      --prefix PATH : ${
        lib.makeBinPath [
          skopeo
          yq-go
        ]
      }
  '';

  meta = {
    description = "Verify changed OCI image references in omnissiah PRs";
    mainProgram = "dependency-images";
    platforms = lib.platforms.linux;
  };
}
